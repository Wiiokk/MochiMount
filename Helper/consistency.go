package main

import (
	"context"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Finder sometimes discards a provisional zero-byte file and exclusively recreates it.
// 123 can acknowledge DELETE while PROPFIND still sees that name. Wait for a real 404
// before returning to Finder's fallback copy. A successful DELETE is never replayed.
func (r *relay) waitForDeletion(parent context.Context, target *url.URL) {
	ctx, cancel := context.WithTimeout(parent, 6*time.Second)
	defer cancel()
	const probe = `<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>`
	u := *target
	u.Host = r.remote.Host
	u.Scheme = r.remote.Scheme
	for _, pause := range []time.Duration{0, 250 * time.Millisecond, 600 * time.Millisecond, 1300 * time.Millisecond, 2 * time.Second} {
		if pause > 0 {
			timer := time.NewTimer(pause)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
		}
		q, err := http.NewRequestWithContext(ctx, "PROPFIND", u.String(), strings.NewReader(probe))
		if err != nil {
			return
		}
		q.SetBasicAuth(r.c.Username, r.c.Password)
		q.Header.Set("Depth", "0")
		q.Header.Set("Content-Type", "application/xml")
		result, err := r.transport.RoundTrip(q)
		if err != nil {
			return
		}
		io.Copy(io.Discard, io.LimitReader(result.Body, 32768))
		result.Body.Close()
		if result.StatusCode != 207 {
			return
		}
	}
}
