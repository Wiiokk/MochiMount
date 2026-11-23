package main

import (
	"net/url"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

var legacyHost = regexp.MustCompile(`^webdav-[0-9]+\.pd1\.123pan\.cn$`)

// The 123 application-password endpoint accepts DAV. Its new-name restrictions also
// apply to Finder creations. Existing remote names remain readable and deletable.
func invalidNewName(origin *url.URL, name string) bool {
	host := strings.ToLower(origin.Hostname())
	if origin.Scheme != "https" || (origin.Port() != "" && origin.Port() != "443") ||
		(host != "webdav.123pan.cn" && !legacyHost.MatchString(host)) {
		return false
	}
	return strings.TrimSpace(name) == "" || strings.ContainsAny(name, `"\/:*?|><`) ||
		strings.IndexFunc(name, unicode.IsControl) >= 0 || utf8.RuneCountInString(name) > 255
}
