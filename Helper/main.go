// KCloudRelay forwards a single mounted DAV collection. System WebDAV remains responsible
// for Finder filesystem semantics. Private credentials arrive once, on an inherited pipe.
package main

/*
#include <sys/param.h>
#include <sys/mount.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
static int own_mount(const char *point, const char *source) {
    struct statfs *list = NULL;
    int n = getmntinfo_r_np(&list, MNT_NOWAIT);
    if (n <= 0 || !list) return -1;
    int hit = 0;
    for(int i=0; i<n; i++) {
        if (list[i].f_owner == getuid() && strcmp(list[i].f_fstypename, "webdav") == 0 &&
            strcmp(list[i].f_mntonname, point) == 0 &&
            strncmp(list[i].f_mntfromname, source, strlen(source)) == 0) {hit=1; break;}
    }
    free(list);
    return hit;
}
*/
import "C"

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"
)

type config struct {
	Endpoint, Username, Password, Token, MountPath, Directory string
	Port                                                      int
}

type activity struct {
	requestPath string
	ID          string `json:"id"`
	Name        string `json:"name"`
	Done        int64  `json:"done"`
	Total       *int64 `json:"total"`
	State       string `json:"state"`
	Message     string `json:"message"`
	Started     int64  `json:"started"`
}
type ledger struct {
	sync.Mutex
	items     []*activity
	dirty     bool
	directory string
}

func atomicJSON(file string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(file), ".kcloud-state-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(data)
	closeErr := tmp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(tmp.Name(), file)
}
func (l *ledger) flush() {
	l.Lock()
	defer l.Unlock()
	if l.dirty && atomicJSON(filepath.Join(l.directory, "activity.json"), l.items) == nil {
		l.dirty = false
	}
}
func (l *ledger) begin(requestPath string, size int64) *activity {
	var nonce [16]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return nil
	}
	id := fmt.Sprintf("%x-%x-%x-%x-%x", nonce[0:4], nonce[4:6], nonce[6:8], nonce[8:10], nonce[10:16])
	a := &activity{ID: id, Name: path.Base(requestPath), requestPath: requestPath, State: "running", Started: time.Now().UnixMilli()}
	if size >= 0 {
		a.Total = &size
	}
	l.Lock()
	// Finder first creates a zero-length resource, then opens it for the content PUT.
	// Fold these provisional writes into the next request for that exact path.
	kept := l.items[:0]
	for _, row := range l.items {
		if row.requestPath == requestPath && row.State == "succeeded" && row.Done == 0 && a.Started-row.Started < 120000 {
			continue
		}
		kept = append(kept, row)
	}
	l.items = append([]*activity{a}, kept...)
	if len(l.items) > 60 {
		for i := len(l.items) - 1; i >= 0; i-- {
			if l.items[i].State != "running" {
				l.items = append(l.items[:i], l.items[i+1:]...)
				break
			}
		}
	}
	l.dirty = true
	l.Unlock()
	l.flush()
	return a
}

type countBody struct {
	io.ReadCloser
	l *ledger
	a *activity
}

func (b *countBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if n > 0 {
		b.l.Lock()
		b.a.Done += int64(n)
		b.l.dirty = true
		b.l.Unlock()
	}
	return n, err
}
func (l *ledger) finish(a *activity, code int) {
	if a == nil {
		return
	}
	l.Lock()
	if code == 200 || code == 201 || code == 204 {
		a.State = "succeeded"
		a.Message = fmt.Sprintf("服务器已确认 · HTTP %d", code)
		if a.Done == 0 {
			a.Message = "服务器确认了 0 字节写入。访达也会用此请求预创建文件。"
		}
	} else {
		a.State = "failed"
		if code == 422 {
			a.Message = "名称不符合云盘要求。请在原应用中缩短名称，或移除保留符号后重试。"
		} else if code == 507 {
			a.Message = "云端空间不足。请核对剩余容量后再试。"
		} else if code == 413 {
			a.Message = "云端拒绝此文件大小，请核对单文件上传限制。"
		} else if code == 0 {
			a.Message = "网络传输中断。请在访达中核对目标，再从原应用重试。"
		} else {
			a.Message = fmt.Sprintf("服务器返回 HTTP %d。请在访达中核对目标。", code)
		}
	}
	l.dirty = true
	l.Unlock()
	l.flush()
}

type relay struct {
	c             config
	remote, local *url.URL
	transport     *http.Transport
	activity      *ledger
}

func cleanUnder(root string, u *url.URL) bool {
	if u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	p := u.Path
	raw := strings.ToLower(u.EscapedPath())
	if strings.Contains(raw, "%2f") || strings.Contains(raw, "%5c") || strings.ContainsAny(p, "\x00\\") {
		return false
	}
	for _, s := range strings.Split(p, "/") {
		if s == "." || s == ".." {
			return false
		}
	}
	base := strings.TrimRight(root, "/")
	return p == base || strings.HasPrefix(p, base+"/")
}
func sameOrigin(a, b *url.URL) bool {
	return strings.EqualFold(a.Scheme, b.Scheme) && strings.EqualFold(a.Host, b.Host)
}
func (r *relay) request(w http.ResponseWriter, req *http.Request) {
	user, pwd, ok := req.BasicAuth()
	if !ok || user != "kcloud" || subtle.ConstantTimeCompare([]byte(pwd), []byte(r.c.Token)) != 1 {
		w.Header().Set("WWW-Authenticate", `Basic realm="KCloud+"`)
		w.WriteHeader(401)
		return
	}
	if req.Host != r.local.Host {
		http.Error(w, "Invalid host", 400)
		return
	}
	switch req.Method {
	case "OPTIONS", "PROPFIND", "GET", "HEAD", "PUT", "MKCOL", "DELETE", "LOCK", "UNLOCK", "PROPPATCH", "MOVE", "COPY":
	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if req.Method == "OPTIONS" && (req.URL.Path == "/" || req.URL.Path == "*") {
		copyURL := *req.URL
		copyURL.Path = r.remote.Path
		copyURL.RawPath = r.remote.RawPath
		req.URL = &copyURL
	}
	if !cleanUnder(r.remote.Path, req.URL) {
		http.Error(w, "Outside mounted collection", 403)
		return
	}
	if d := req.Header.Get("Destination"); d != "" {
		dst, err := url.Parse(d)
		if err != nil || (dst.IsAbs() && !sameOrigin(dst, r.local)) || dst.Host != "" && !dst.IsAbs() || !cleanUnder(r.remote.Path, dst) {
			http.Error(w, "Invalid DAV destination", 403)
			return
		}
		if invalidNewName(r.remote, path.Base(dst.Path)) {
			http.Error(w, "Invalid destination filename", 422)
			return
		}
		dst.Scheme = r.remote.Scheme
		dst.Host = r.remote.Host
		req.Header.Set("Destination", dst.String())
	}
	if tagged := req.Header.Get("If"); tagged != "" {
		req.Header.Set("If", strings.ReplaceAll(tagged, "<"+r.local.Scheme+"://"+r.local.Host+"/", "<"+r.remote.Scheme+"://"+r.remote.Host+"/"))
	}
	if req.Method == "MKCOL" && invalidNewName(r.remote, path.Base(req.URL.Path)) {
		http.Error(w, "Invalid filename", 422)
		return
	}
	var op *activity
	if req.Method == "PUT" {
		base := path.Base(req.URL.Path)
		if base != ".DS_Store" && !strings.HasPrefix(base, "._") {
			total := req.ContentLength
			if total < 0 {
				if hinted, err := strconv.ParseInt(req.Header.Get("X-Expected-Entity-Length"), 10, 64); err == nil && hinted >= 0 {
					total = hinted
				}
			}
			op = r.activity.begin(req.URL.Path, total)
		}
		if invalidNewName(r.remote, path.Base(req.URL.Path)) {
			r.activity.finish(op, 422)
			http.Error(w, "Invalid filename", 422)
			return
		}
		if op != nil && req.Body != nil {
			req.Body = &countBody{req.Body, r.activity, op}
		}
	}
	proxy := httputil.ReverseProxy{
		Transport: r.transport, ErrorLog: log.New(io.Discard, "", 0),
		Rewrite: func(p *httputil.ProxyRequest) {
			p.Out.URL.Scheme = r.remote.Scheme
			p.Out.URL.Host = r.remote.Host
			p.Out.Host = r.remote.Host
			if req.Method == "PROPFIND" {
				p.Out.Header.Del("Accept-Encoding")
			}
			p.Out.Header.Del("Cookie")
			p.Out.Header.Del("Proxy-Authorization")
			p.Out.SetBasicAuth(r.c.Username, r.c.Password)
			p.Out.Header.Del("Forwarded")
			p.Out.Header.Del("X-Forwarded-For")
		},
		ModifyResponse: func(resp *http.Response) error {
			// Only authenticated upstream destinations are mapped back into the local collection.
			for _, key := range []string{"Location", "Content-Location"} {
				if v := resp.Header.Get(key); v != "" {
					u, err := url.Parse(v)
					if err == nil && sameOrigin(u, r.remote) && cleanUnder(r.remote.Path, u) {
						u.Host = r.local.Host
						u.Scheme = r.local.Scheme
						resp.Header.Set(key, u.String())
					} else if key == "Location" && err == nil && u.IsAbs() && !sameOrigin(u, r.remote) {
						// Signed content redirects can be followed without upstream or local credentials.
						if (req.Method != "GET" && req.Method != "HEAD") || u.Scheme != "https" || u.User != nil {
							return errors.New("unsupported redirect")
						}
						publicReq, err := http.NewRequestWithContext(req.Context(), req.Method, u.String(), nil)
						if err != nil {
							return err
						}
						for _, h := range []string{"Range", "If-Range", "If-None-Match", "If-Modified-Since"} {
							if s := req.Header.Get(h); s != "" {
								publicReq.Header.Set(h, s)
							}
						}
						client := http.Client{Transport: r.transport, CheckRedirect: func(n *http.Request, via []*http.Request) error {
							if len(via) > 4 || n.URL.Scheme != "https" || n.URL.User != nil {
								return errors.New("unsupported redirect")
							}
							return nil
						}}
						fetched, err := client.Do(publicReq)
						if err != nil {
							return err
						}
						resp.Body.Close()
						*resp = *fetched
					}
				}
			}
			if req.Method == "DELETE" && (resp.StatusCode == 204 || resp.StatusCode == 200) {
				r.waitForDeletion(req.Context(), req.URL)
			}
			if req.Method == "PROPFIND" && resp.StatusCode == 207 {
				if err := normalizeListing(resp, r); err != nil {
					return err
				}
			}
			resp.Header.Del("Set-Cookie")
			r.activity.finish(op, resp.StatusCode)
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, q *http.Request, e error) {
			r.activity.finish(op, 0)
			http.Error(w, "Upstream WebDAV unavailable", 502)
		},
	}
	proxy.ServeHTTP(w, req)
}
func run() error {
	var c config
	if err := json.NewDecoder(io.LimitReader(os.Stdin, 65536)).Decode(&c); err != nil {
		return errors.New("configuration")
	}
	os.Stdin.Close()
	remote, err := url.Parse(c.Endpoint)
	if err != nil || remote.Host == "" || remote.User != nil || remote.RawQuery != "" || remote.Fragment != "" || len(c.Token) < 24 || !filepath.IsAbs(c.Directory) || !filepath.IsAbs(c.MountPath) {
		return errors.New("configuration")
	}
	if remote.Scheme != "https" && !(remote.Scheme == "http" && (remote.Hostname() == "127.0.0.1" || remote.Hostname() == "localhost" || remote.Hostname() == "::1")) {
		return errors.New("scheme")
	}
	ln, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", c.Port))
	if err != nil {
		return err
	}
	defer ln.Close()
	local := &url.URL{Scheme: "http", Host: ln.Addr().String()}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.MaxIdleConnsPerHost = 12
	transport.ResponseHeaderTimeout = 150 * time.Second
	transport.DisableCompression = true
	l := &ledger{directory: c.Directory, items: []*activity{}, dirty: true}
	if prior, err := os.ReadFile(filepath.Join(c.Directory, "activity.json")); err == nil && len(prior) < 2<<20 {
		var rows []*activity
		if json.Unmarshal(prior, &rows) == nil {
			for _, row := range rows {
				if row == nil {
					continue
				}
				if row.State == "running" {
					row.State = "failed"
					row.Message = "传输助手重新启动，云端结果待核对。"
				}
				l.items = append(l.items, row)
				if len(l.items) >= 60 {
					break
				}
			}
		}
	}
	l.flush()
	r := relay{c: c, local: local, remote: remote, transport: transport, activity: l}
	if err := atomicJSON(filepath.Join(c.Directory, "ready.json"), map[string]int{"port": ln.Addr().(*net.TCPAddr).Port}); err != nil {
		return err
	}
	// A Swift app restart leaves the kernel's mounted volume and this helper intact.
	// The helper exits after the kernel releases the volume, even if the app has quit.
	point, origin := C.CString(c.MountPath), C.CString(local.String()+"/")
	defer C.free(unsafe.Pointer(point))
	defer C.free(unsafe.Pointer(origin))
	server := &http.Server{Handler: http.HandlerFunc(r.request), ReadHeaderTimeout: 15 * time.Second, IdleTimeout: 75 * time.Second, ErrorLog: log.New(io.Discard, "", 0)}
	finished := make(chan struct{})
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		t := time.NewTicker(250 * time.Millisecond)
		defer t.Stop()
		last := time.Now()
		seen := false
		miss := 0
		for {
			select {
			case <-finished:
				return
			case <-t.C:
				l.flush()
				if time.Since(last) < 3*time.Second {
					continue
				}
				last = time.Now()
				active := int(C.own_mount(point, origin))
				if active < 0 {
					continue
				}
				if active == 1 {
					seen = true
					miss = 0
				} else {
					miss++
				}
				if (seen && miss >= 3) || (!seen && miss >= 60) {
					server.Close()
					return
				}
			}
		}
	}()
	err = server.Serve(ln)
	close(finished)
	<-stopped
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}
func main() {
	if run() != nil {
		os.Exit(1)
	}
}
