package errintake

import (
	"encoding/json"
	"net/url"
	"regexp"
	"strings"
)

const filtered = "[Filtered]"

var sensitiveKey = regexp.MustCompile(`(?i)password|passwd|secret|token|api_key|apikey|auth|credential|private_key|session`)

var droppedHeaders = map[string]bool{"cookie": true, "authorization": true, "proxy-authorization": true, "x-api-key": true}

// Scrub removes secrets from a decoded event in place.
func Scrub(ev map[string]any) {
	if req, ok := ev["request"].(map[string]any); ok {
		delete(req, "cookies")
		scrubHeaders(req)
		switch d := req["data"].(type) {
		case string:
			req["data"] = scrubString(d)
		case nil:
		default:
			req["data"] = scrubValue(d)
		}
		if u, ok := req["url"].(string); ok {
			req["url"] = scrubURL(u)
		}
		if e, ok := req["env"]; ok {
			req["env"] = scrubValue(e)
		}
		switch q := req["query_string"].(type) {
		case string:
			req["query_string"] = scrubQueryString(q)
		case map[string]any, []any:
			req["query_string"] = scrubValue(q)
		}
	}
	scrubBreadcrumbs(ev)
	for _, k := range []string{"extra", "contexts", "tags"} {
		if v, ok := ev[k]; ok {
			ev[k] = scrubValue(v)
		}
	}
	if u, ok := ev["user"].(map[string]any); ok {
		delete(u, "ip_address")
	}
	for _, st := range stacktraces(ev) {
		for _, f := range frames(st) {
			delete(f, "vars")
		}
	}
}

// scrubValue filters values under sensitive keys, recursing into maps and lists.
// A list of two-element [name, value] pairs is treated as key/value too.
func scrubValue(v any) any {
	switch t := v.(type) {
	case map[string]any:
		for k, val := range t {
			if sensitiveKey.MatchString(k) {
				t[k] = filtered
			} else {
				t[k] = scrubValue(val)
			}
		}
	case []any:
		for i, e := range t {
			if p, ok := e.([]any); ok && len(p) == 2 {
				if name, ok := p[0].(string); ok && sensitiveKey.MatchString(name) {
					p[1] = filtered
					continue
				}
			}
			t[i] = scrubValue(e)
		}
	}
	return v
}

func scrubHeaders(req map[string]any) {
	switch h := req["headers"].(type) {
	case map[string]any:
		for k := range h {
			if droppedHeaders[strings.ToLower(k)] {
				delete(h, k)
			}
		}
		scrubValue(h)
	case []any:
		kept := h[:0]
		for _, e := range h {
			if p, ok := e.([]any); ok && len(p) == 2 {
				if name, ok := p[0].(string); ok && droppedHeaders[strings.ToLower(name)] {
					continue
				}
			}
			kept = append(kept, e)
		}
		scrubValue(kept)
		req["headers"] = kept
	}
}

func scrubQueryString(q string) string {
	parts := strings.Split(q, "&")
	for i, p := range parts {
		k, _, found := strings.Cut(p, "=")
		if dk, err := url.QueryUnescape(k); err == nil {
			k = dk
		}
		if found && sensitiveKey.MatchString(k) {
			parts[i] = strings.SplitN(p, "=", 2)[0] + "=" + filtered
		}
	}
	return strings.Join(parts, "&")
}

// stacktraces returns every stacktrace object in the event: exception.values[],
// threads.values[] and the top-level stacktrace.
func stacktraces(ev map[string]any) []map[string]any {
	var out []map[string]any
	if st, ok := ev["stacktrace"].(map[string]any); ok {
		out = append(out, st)
	}
	for _, k := range []string{"exception", "threads"} {
		var vals []any
		switch t := ev[k].(type) {
		case map[string]any:
			vals, _ = t["values"].([]any)
		case []any:
			vals = t
		}
		for _, v := range vals {
			if m, ok := v.(map[string]any); ok {
				if st, ok := m["stacktrace"].(map[string]any); ok {
					out = append(out, st)
				}
			}
		}
	}
	return out
}

func frames(st map[string]any) []map[string]any {
	raw, _ := st["frames"].([]any)
	out := make([]map[string]any, 0, len(raw))
	for _, f := range raw {
		if m, ok := f.(map[string]any); ok {
			out = append(out, m)
		}
	}
	return out
}

func marshalLen(v any) int {
	b, _ := json.Marshal(v)
	return len(b)
}

// Trim returns the event as JSON of at most max bytes where possible, cutting in
// order: breadcrumbs (oldest first), pre/post context then context_line, then
// middle frames (first 10 and last 10 of each stacktrace survive). If the event
// is still over max after all cuts, the over-size JSON is returned.
func Trim(ev map[string]any, max int) []byte {
	b, _ := json.Marshal(ev)
	if len(b) <= max {
		return b
	}
	trimBreadcrumbs(ev, len(b)-max)
	if b, _ = json.Marshal(ev); len(b) <= max {
		return b
	}
	for _, keys := range [][]string{{"pre_context", "post_context"}, {"context_line"}} {
		for _, st := range stacktraces(ev) {
			for _, f := range frames(st) {
				for _, k := range keys {
					delete(f, k)
				}
			}
		}
		if b, _ = json.Marshal(ev); len(b) <= max {
			return b
		}
	}
	for _, st := range stacktraces(ev) {
		if fr, _ := st["frames"].([]any); len(fr) > 20 {
			st["frames"] = append(append([]any{}, fr[:10]...), fr[len(fr)-10:]...)
		}
	}
	b, _ = json.Marshal(ev)
	return b
}

// trimBreadcrumbs drops oldest breadcrumbs until about `excess` bytes are freed.
func trimBreadcrumbs(ev map[string]any, excess int) {
	var list []any
	holder, isMap := ev["breadcrumbs"].(map[string]any)
	if isMap {
		list, _ = holder["values"].([]any)
	} else {
		list, _ = ev["breadcrumbs"].([]any)
	}
	n := 0
	for n < len(list) && excess > 0 {
		excess -= marshalLen(list[n]) + 1
		n++
	}
	if n == 0 {
		return
	}
	list = list[n:]
	if isMap {
		holder["values"] = list
	} else {
		ev["breadcrumbs"] = list
	}
}

// scrubString scrubs a string body: JSON objects/arrays are parsed and scrubbed,
// form-encoded strings go through the query-string scrubber, anything else is kept.
func scrubString(s string) string {
	if t := strings.TrimSpace(s); strings.HasPrefix(t, "{") || strings.HasPrefix(t, "[") {
		var v any
		if json.Unmarshal([]byte(t), &v) == nil {
			b, _ := json.Marshal(scrubValue(v))
			return string(b)
		}
	}
	if strings.Contains(s, "=") {
		return scrubQueryString(s)
	}
	return s
}

// scrubURL scrubs the query and fragment of a URL, leaving the rest intact.
func scrubURL(s string) string {
	rest, frag, hasFrag := strings.Cut(s, "#")
	base, query, hasQuery := strings.Cut(rest, "?")
	if hasQuery {
		base += "?" + scrubQueryString(query)
	}
	if hasFrag {
		base += "#" + scrubQueryString(frag)
	}
	return base
}

func scrubBreadcrumbs(ev map[string]any) {
	var list []any
	switch b := ev["breadcrumbs"].(type) {
	case map[string]any:
		list, _ = b["values"].([]any)
	case []any:
		list = b
	}
	for _, c := range list {
		crumb, ok := c.(map[string]any)
		if !ok {
			continue
		}
		if d, ok := crumb["data"]; ok {
			crumb["data"] = scrubValue(d)
			if m, ok := crumb["data"].(map[string]any); ok {
				if u, ok := m["url"].(string); ok {
					m["url"] = scrubURL(u)
				}
			}
		}
	}
}
