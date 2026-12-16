package router

import (
	"strings"
	"testing"
)

func TestParseHostRequestsSumsPerHost(t *testing.T) {
	in := `# HELP caddy_http_requests_total Counter of HTTP(S) requests made.
# TYPE caddy_http_requests_total counter
caddy_http_requests_total{handler="reverse_proxy",host="a.wokku.app",server="wokku"} 7
caddy_http_requests_total{handler="rewrite",host="a.wokku.app",server="wokku"} 2
caddy_http_requests_total{handler="reverse_proxy",host="b.example.com",server="wokku"} 1.0
caddy_http_requests_total{handler="reverse_proxy",host="_other",server="wokku"} 99
caddy_http_request_duration_seconds_count{host="a.wokku.app"} 5
`
	got := parseHostRequests(strings.NewReader(in))
	if got["a.wokku.app"] != 9 || got["b.example.com"] != 1 {
		t.Fatalf("got %v", got)
	}
	if _, ok := got["_other"]; ok {
		t.Error("_other must be dropped")
	}
	if len(got) != 2 {
		t.Errorf("unexpected hosts: %v", got)
	}
}

func TestParseHostRequestsEmpty(t *testing.T) {
	if got := parseHostRequests(strings.NewReader("garbage\n")); len(got) != 0 {
		t.Errorf("got %v", got)
	}
}

func TestHostRequestsNilManager(t *testing.T) {
	var m *Manager
	if m.HostRequests(nil) != nil {
		t.Error("nil manager must return nil")
	}
}

func TestParseHostTraffic(t *testing.T) {
	in := `caddy_http_requests_total{handler="headers",host="a.wokku.app",server="wokku"} 9
caddy_http_request_duration_seconds_bucket{code="200",handler="headers",host="a.wokku.app",method="GET",server="wokku",le="0.005"} 1
caddy_http_request_duration_seconds_bucket{code="200",handler="headers",host="a.wokku.app",method="GET",server="wokku",le="10"} 3
caddy_http_request_duration_seconds_bucket{code="200",handler="headers",host="a.wokku.app",method="GET",server="wokku",le="+Inf"} 3
caddy_http_request_duration_seconds_sum{code="200",handler="headers",host="a.wokku.app",method="GET",server="wokku"} 1.5
caddy_http_request_duration_seconds_count{code="200",handler="headers",host="a.wokku.app",method="GET",server="wokku"} 3
caddy_http_request_duration_seconds_bucket{code="200",handler="headers",host="a.wokku.app",method="POST",server="wokku",le="0.005"} 1
caddy_http_request_duration_seconds_bucket{code="200",handler="headers",host="a.wokku.app",method="POST",server="wokku",le="+Inf"} 2
caddy_http_request_duration_seconds_sum{code="200",handler="headers",host="a.wokku.app",method="POST",server="wokku"} 0.5
caddy_http_request_duration_seconds_count{code="200",handler="headers",host="a.wokku.app",method="POST",server="wokku"} 2
caddy_http_request_duration_seconds_count{code="404",handler="headers",host="a.wokku.app",method="GET",server="wokku"} 1
caddy_http_request_duration_seconds_count{code="501",handler="headers",host="a.wokku.app",method="GET",server="wokku"} 1
caddy_http_request_duration_seconds_count{code="502",handler="headers",host="a.wokku.app",method="GET",server="wokku"} 2
caddy_http_request_duration_seconds_count{code="308",handler="static_response",host="a.wokku.app",method="GET",server="wokku"} 4
caddy_http_request_duration_seconds_count{code="101",handler="headers",host="a.wokku.app",method="GET",server="wokku"} 50
caddy_http_request_duration_seconds_count{code="200",handler="headers",host="_other",method="GET",server="wokku"} 99
caddy_http_request_duration_seconds_count{code="200",host="a.wokku.app"} notanumber
caddy_http_request_duration_seconds_count{garbage
`
	reqs, tr, bounds := parseTraffic(strings.NewReader(in))
	if reqs["a.wokku.app"] != 9 {
		t.Fatalf("reqs = %v", reqs)
	}
	if _, ok := tr["_other"]; ok || len(tr) != 1 {
		t.Fatalf("traffic hosts = %v", tr)
	}
	a := tr["a.wokku.app"]
	want := map[string]int64{"2xx": 5, "3xx": 4, "4xx": 1, "5xx": 3}
	for k, v := range want {
		if a.Classes[k] != v {
			t.Errorf("class %s = %d, want %d (%v)", k, a.Classes[k], v, a.Classes)
		}
	}
	if len(a.Classes) != 4 || a.Count != 13 || a.Sum != 2.0 {
		t.Errorf("classes=%v count=%d sum=%v", a.Classes, a.Count, a.Sum)
	}
	if len(a.Buckets) != 12 || a.Buckets[0] != 2 || a.Buckets[9] != 0 || a.Buckets[10] != 3 || a.Buckets[11] != 5 {
		t.Errorf("buckets = %v", a.Buckets)
	}
	wantB := []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10}
	if len(bounds) != len(wantB) {
		t.Fatalf("bounds = %v", bounds)
	}
	for i := range wantB {
		if bounds[i] != wantB[i] {
			t.Fatalf("bounds = %v", bounds)
		}
	}
}
