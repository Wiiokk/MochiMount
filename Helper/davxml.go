package main

import (
	"bytes"
	"encoding/xml"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Preserve original namespaces and extension properties, including anything unknown to
// the relay. Only the text of DAV:creationdate and localizable DAV:href needs adapting.
func finderXML(body []byte, r *relay) ([]byte, error) {
	var output bytes.Buffer
	decoder := xml.NewDecoder(bytes.NewReader(body))
	var stack []xml.Name
	last := int64(0)
	for {
		token, err := decoder.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		end := decoder.InputOffset()
		raw := body[last:end]
		switch t := token.(type) {
		case xml.StartElement:
			stack = append(stack, t.Name)
		case xml.EndElement:
			if len(stack) > 0 {
				stack = stack[:len(stack)-1]
			}
		case xml.CharData:
			if len(stack) > 0 && stack[len(stack)-1].Space == "DAV:" {
				key := stack[len(stack)-1].Local
				text := strings.TrimSpace(string(t))
				switch key {
				case "creationdate":
					if d, e := http.ParseTime(text); e == nil && d.Year() > 1 {
						raw = []byte(d.UTC().Format(time.RFC3339))
					}
				case "href":
					if u, e := url.Parse(text); e == nil && sameOrigin(u, r.remote) && cleanUnder(r.remote.Path, u) {
						u.Host = r.local.Host
						u.Scheme = r.local.Scheme
						var value bytes.Buffer
						if e := xml.EscapeText(&value, []byte(u.String())); e != nil {
							return nil, e
						}
						raw = value.Bytes()
					}
				}
			}
		}
		output.Write(raw)
		last = end
	}
	return output.Bytes(), nil
}

type prefixReader struct {
	io.Reader
	io.Closer
}

func normalizeListing(resp *http.Response, r *relay) error {
	const max = 16 << 20
	if resp.ContentLength > max || resp.Header.Get("Content-Encoding") != "" {
		return nil
	}
	original := resp.Body
	data, err := io.ReadAll(io.LimitReader(original, max+1))
	if err != nil {
		return err
	}
	if len(data) > max {
		resp.Body = &prefixReader{io.MultiReader(bytes.NewReader(data), original), original}
		return nil
	}
	original.Close()
	// Servers occasionally return invalid XML. Leave the original error visible to the OS.
	fixed, err := finderXML(data, r)
	if err != nil {
		fixed = data
	}
	resp.ContentLength = int64(len(fixed))
	resp.Header.Set("Content-Length", strconv.Itoa(len(fixed)))
	resp.Body = io.NopCloser(bytes.NewReader(fixed))
	return nil
}
