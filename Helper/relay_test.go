package main

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestProgressAndServerAcknowledgement(t *testing.T) {
	const payload = "a file on the mounted volume"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		u, p, ok := q.BasicAuth()
		if !ok || u != "remote" || p != "remote-pass" {
			t.Error("upstream authentication")
		}
		data, _ := io.ReadAll(q.Body)
		if string(data) != payload {
			t.Error("content mismatch")
		}
		w.WriteHeader(201)
	}))
	defer upstream.Close()
	remote, _ := url.Parse(upstream.URL + "/webdav")
	local, _ := url.Parse("http://127.0.0.1:54321")
	jobs := &ledger{directory: t.TempDir()}
	proxy := &relay{c: config{Token: "local-token", Username: "remote", Password: "remote-pass"}, remote: remote, local: local, transport: http.DefaultTransport.(*http.Transport).Clone(), activity: jobs}
	perform := func(method, p string, auth bool) int {
		req := httptest.NewRequest(method, local.String()+p, strings.NewReader(payload))
		if auth {
			req.SetBasicAuth("kcloud", "local-token")
		}
		result := httptest.NewRecorder()
		proxy.request(result, req)
		return result.Code
	}
	if got := perform("PUT", "/webdav/one.txt", false); got != 401 {
		t.Fatal(got)
	}
	if got := perform("PUT", "/sibling/one.txt", true); got != 403 {
		t.Fatal(got)
	}
	if got := perform("PUT", "/webdav/one.txt", true); got != 201 {
		t.Fatal(got)
	}
	if len(jobs.items) != 1 || jobs.items[0].Done != int64(len(payload)) || jobs.items[0].State != "succeeded" {
		t.Fatal("expected acknowledged upload")
	}
}
func TestFinderXMLKeepsRemoteDates(t *testing.T) {
	input := []byte(`<d:multistatus xmlns:d="DAV:" xmlns:v="vendor"><d:response><d:href>https://cloud.example/webdav/a%20b</d:href><d:prop><d:creationdate>Mon, 23 Nov 2026 03:27:45 GMT</d:creationdate><d:getlastmodified>Mon, 23 Nov 2026 03:27:45 GMT</d:getlastmodified><v:creationdate>leave alone</v:creationdate></d:prop></d:response></d:multistatus>`)
	remote, _ := url.Parse("https://cloud.example/webdav")
	local, _ := url.Parse("http://127.0.0.1:8000")
	output, err := finderXML(input, &relay{remote: remote, local: local})
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"2026-11-23T03:27:45Z", "http://127.0.0.1:8000/webdav/a%20b", "<v:creationdate>leave alone</v:creationdate>", "<d:getlastmodified>Mon, 23 Nov 2026 03:27:45 GMT</d:getlastmodified>"} {
		if !bytes.Contains(output, []byte(want)) {
			t.Fatal(want)
		}
	}
}

func TestDeleteWaitsForRemoteVisibilityWithoutRepeatingDelete(t *testing.T) {
	deletes, checks := 0, 0
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		switch q.Method {
		case "DELETE":
			deletes++
			w.WriteHeader(204)
		case "PROPFIND":
			checks++
			if checks == 1 {
				w.WriteHeader(207)
			} else {
				w.WriteHeader(404)
			}
		default:
			t.Error("unexpected method", q.Method)
		}
	}))
	defer up.Close()
	remote, _ := url.Parse(up.URL + "/webdav")
	local, _ := url.Parse("http://127.0.0.1:54321")
	r := &relay{c: config{Token: "local-token"}, remote: remote, local: local, activity: &ledger{directory: t.TempDir()}, transport: http.DefaultTransport.(*http.Transport).Clone()}
	req := httptest.NewRequest("DELETE", local.String()+"/webdav/file", nil)
	req.SetBasicAuth("kcloud", "local-token")
	w := httptest.NewRecorder()
	r.request(w, req)
	if w.Code != 204 || deletes != 1 || checks != 2 {
		t.Fatal(w.Code, deletes, checks)
	}
}
func TestFinderProvisionalWriteMergesWithDataWrite(t *testing.T) {
	l := ledger{directory: t.TempDir()}
	dummy := l.begin("/webdav/first/file", 0)
	l.finish(dummy, 201)
	other := l.begin("/webdav/second/file", 0)
	l.finish(other, 201)
	l.begin("/webdav/first/file", 2097152)
	if len(l.items) != 2 || l.items[0].State != "running" || l.items[1].requestPath != "/webdav/second/file" {
		t.Fatal("incorrect grouping")
	}
}
