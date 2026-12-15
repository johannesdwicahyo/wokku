package errintake

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func decode(t *testing.T, s string) map[string]any {
	t.Helper()
	m, err := ParseStore([]byte(s))
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func TestScrubRemovesSecrets(t *testing.T) {
	frame := `{"function":"f","context_line":"x := 1","vars":{"v":"VARSECRET"}}`
	ev := decode(t, `{
	 "request":{"cookies":"COOKIESECRET",
	  "headers":{"Authorization":"AUTHSECRET","cookie":"COOKIEHDR","Accept":"text/html"},
	  "data":{"password":"PWSECRET","name":"bob","nested":{"api_key":"NESTSECRET"}},
	  "query_string":"a=1&token=QSECRET"},
	 "extra":{"api_key":"EXTRASECRET","ok":"fine"},
	 "contexts":{"app":{"secret_thing":"CTXSECRET"}},
	 "user":{"ip_address":"1.2.3.4","id":"u1"},
	 "exception":{"values":[{"type":"E","stacktrace":{"frames":[`+frame+`]}}]},
	 "threads":{"values":[{"stacktrace":{"frames":[`+frame+`]}}]},
	 "stacktrace":{"frames":[`+frame+`]}}`)
	Scrub(ev)
	b, _ := json.Marshal(ev)
	s := string(b)
	for _, bad := range []string{"AUTHSECRET", "COOKIESECRET", "COOKIEHDR", "PWSECRET", "QSECRET", "NESTSECRET", "EXTRASECRET", "CTXSECRET", "1.2.3.4", "VARSECRET", `"vars"`} {
		if strings.Contains(s, bad) {
			t.Errorf("still contains %q: %s", bad, s)
		}
	}
	for _, good := range []string{"[Filtered]", "a=1", "context_line", "text/html", "bob", "fine"} {
		if !strings.Contains(s, good) {
			t.Errorf("missing %q: %s", good, s)
		}
	}
}

func TestScrubHeaderPairsAndQueryMap(t *testing.T) {
	ev := decode(t, `{"request":{"headers":[["Authorization","A1"],["X-Api-Key","K1"],["X-Session-Id","S1"],["Accept","ok"]],
	 "query_string":[["a","1"],["token","T1"]]}}`)
	Scrub(ev)
	s := string(Trim(ev, 1<<20))
	for _, bad := range []string{"A1", "K1", "S1", "T1"} {
		if strings.Contains(s, bad) {
			t.Errorf("still contains %q: %s", bad, s)
		}
	}
	if !strings.Contains(s, `"Accept","ok"`) {
		t.Errorf("lost safe header: %s", s)
	}
}

func TestTrimOrder(t *testing.T) {
	var crumbs, frs []any
	for i := 0; i < 1000; i++ {
		crumbs = append(crumbs, map[string]any{"message": strings.Repeat("c", 100), "i": i})
	}
	for i := 0; i < 10000; i++ {
		frs = append(frs, map[string]any{
			"function": fmt.Sprintf("fn%d", i), "lineno": i,
			"context_line": "line", "pre_context": []any{"p"}, "post_context": []any{"q"},
		})
	}
	ev := map[string]any{
		"breadcrumbs": map[string]any{"values": crumbs},
		"contexts":    map[string]any{"big": strings.Repeat("x", 100000)},
		"exception":   map[string]any{"values": []any{map[string]any{"type": "Boom", "stacktrace": map[string]any{"frames": frs}}}},
	}
	if n := marshalLen(ev); n < 600000 {
		t.Fatalf("test event only %d bytes", n)
	}
	out := Trim(ev, 204800)
	if len(out) > 204800 {
		t.Fatalf("trimmed to %d", len(out))
	}
	got := decode(t, string(out))
	vals := got["exception"].(map[string]any)["values"].([]any)
	if vals[0].(map[string]any)["type"] != "Boom" {
		t.Error("exception type lost")
	}
	fr := vals[0].(map[string]any)["stacktrace"].(map[string]any)["frames"].([]any)
	if len(fr) != 20 {
		t.Fatalf("%d frames", len(fr))
	}
	if fr[0].(map[string]any)["function"] != "fn0" || fr[9].(map[string]any)["function"] != "fn9" ||
		fr[10].(map[string]any)["function"] != "fn9990" || fr[19].(map[string]any)["function"] != "fn9999" {
		t.Error("wrong frames survived")
	}
}

func TestTrimBreadcrumbsFirst(t *testing.T) {
	var crumbs []any
	for i := 0; i < 100; i++ {
		crumbs = append(crumbs, map[string]any{"i": i, "pad": strings.Repeat("c", 100)})
	}
	ev := map[string]any{"breadcrumbs": crumbs, "message": "m"}
	out := string(Trim(ev, 5000))
	if len(out) > 5000 || !strings.Contains(out, `"i":99`) || strings.Contains(out, `"i":0,`) {
		t.Errorf("bad trim: %d bytes", len(out))
	}
}
