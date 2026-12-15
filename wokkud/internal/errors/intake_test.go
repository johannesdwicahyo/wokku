package errintake

import (
	"bytes"
	"compress/gzip"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeQ struct {
	mu   sync.Mutex
	got  [][]byte
	ids  []string
	full bool
}

func (f *fakeQ) Enqueue(appID string, ev []byte) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.full {
		return false
	}
	f.got = append(f.got, ev)
	f.ids = append(f.ids, appID)
	return true
}

const (
	appA  = "11111111-1111-1111-1111-111111111111"
	appB  = "22222222-2222-2222-2222-222222222222"
	keyA  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	keyB  = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	projA = "101" // numeric DSN project ids (@sentry/node requires digits)
	projB = "102"
)

func newTestIntake(apps ...AppKey) (*Intake, *fakeQ) {
	q := &fakeQ{}
	now := time.Unix(1_700_000_000, 0)
	in := NewIntake(q, func() time.Time { return now })
	if len(apps) == 0 {
		apps = []AppKey{{AppID: appA, ProjectID: projA, PublicKey: keyA, PerSecond: 10, Burst: 50}, {AppID: appB, ProjectID: projB, PublicKey: keyB, PerSecond: 10, Burst: 50}}
	}
	in.SetConfig(true, apps)
	return in, q
}

func post(in *Intake, path string, hdr map[string]string, body []byte) *httptest.ResponseRecorder {
	r := httptest.NewRequest("POST", path, bytes.NewReader(body))
	for k, v := range hdr {
		r.Header.Set(k, v)
	}
	w := httptest.NewRecorder()
	in.ServeHTTP(w, r)
	return w
}

func authHdr(key string) map[string]string {
	return map[string]string{"X-Sentry-Auth": "Sentry sentry_version=7, sentry_key=" + key + ", sentry_client=x/1"}
}

const evEnv = "{\"event_id\":\"e1\"}\n{\"type\":\"event\"}\n{\"message\":\"boom\",\"level\":\"error\"}\n"

func TestIntakeAuthSources(t *testing.T) {
	in, q := newTestIntake()
	p := "/api/" + projA + "/envelope/"
	if w := post(in, p, authHdr(keyA), []byte(evEnv)); w.Code != 200 {
		t.Fatalf("header: %d", w.Code)
	}
	if w := post(in, p+"?sentry_key="+keyA, nil, []byte(evEnv)); w.Code != 200 {
		t.Fatalf("query: %d", w.Code)
	}
	dsn := "{\"event_id\":\"e2\",\"dsn\":\"https://" + keyA + "@errors.example.com/" + projA + "\"}\n{\"type\":\"event\"}\n{\"message\":\"x\"}\n"
	if w := post(in, p, nil, []byte(dsn)); w.Code != 200 {
		t.Fatalf("dsn: %d", w.Code)
	}
	if len(q.got) != 3 {
		t.Fatalf("enqueued %d", len(q.got))
	}
	for _, id := range q.ids {
		if id != appA {
			t.Fatalf("forwarded app id %q, want the UUID", id)
		}
	}
	if w := post(in, "/api/"+appA+"/store/", authHdr(keyA), []byte(`{"message":"m"}`)); w.Code != 401 {
		t.Fatalf("UUID path must not authenticate: %d", w.Code)
	}
	if w := post(in, p, authHdr("cccccccccccccccccccccccccccccccc"), []byte(evEnv)); w.Code != 401 {
		t.Fatalf("wrong key: %d", w.Code)
	}
	if w := post(in, p, authHdr(keyB), []byte(evEnv)); w.Code != 401 {
		t.Fatalf("other app key: %d", w.Code)
	}
	if w := post(in, p, nil, []byte(evEnv)); w.Code != 401 {
		t.Fatalf("no key: %d", w.Code)
	}
	_, dropped := in.Counters.Snapshot()
	if dropped[appA]["auth"] != 3 {
		t.Fatalf("auth drops: %v", dropped)
	}
}

func TestIntakeRateLimit(t *testing.T) {
	in, _ := newTestIntake()
	ok, limited := 0, 0
	for i := 0; i < 60; i++ {
		w := post(in, "/api/"+projA+"/store/", authHdr(keyA), []byte(`{"message":"m"}`))
		switch w.Code {
		case 200:
			ok++
		case 429:
			limited++
			if w.Header().Get("Retry-After") != "60" || w.Header().Get("X-Sentry-Rate-Limits") != "60:error:project" {
				t.Fatalf("headers: %v", w.Header())
			}
		}
	}
	if ok != 50 || limited != 10 {
		t.Fatalf("ok=%d limited=%d", ok, limited)
	}
	acc, dropped := in.Counters.Snapshot()
	if acc[appA] != 50 || dropped[appA]["rate"] != 10 {
		t.Fatalf("counters %v %v", acc, dropped)
	}
	acc, _ = in.Counters.Snapshot()
	if len(acc) != 0 {
		t.Fatal("snapshot did not reset")
	}
}

func TestIntakeMonthlyCap(t *testing.T) {
	in, q := newTestIntake(AppKey{AppID: appA, ProjectID: projA, PublicKey: keyA, PerSecond: 10, Burst: 50, OverMonthlyCap: true})
	w := post(in, "/api/"+projA+"/envelope/", authHdr(keyA), []byte(evEnv))
	if w.Code != 429 || w.Header().Get("Retry-After") != "60" {
		t.Fatalf("got %d", w.Code)
	}
	_, dropped := in.Counters.Snapshot()
	if dropped[appA]["monthly_cap"] != 1 || len(q.got) != 0 {
		t.Fatalf("%v %d", dropped, len(q.got))
	}
}

func gz(t *testing.T, write func(w io.Writer)) []byte {
	var b bytes.Buffer
	zw := gzip.NewWriter(&b)
	write(zw)
	zw.Close()
	return b.Bytes()
}

func TestIntakeBombs(t *testing.T) {
	in, _ := newTestIntake()
	p := "/api/" + projA + "/envelope/"
	h := authHdr(keyA)
	if w := post(in, p, h, bytes.Repeat([]byte("a"), 1<<20+100)); w.Code != 413 {
		t.Fatalf("big body: %d", w.Code)
	}
	// 64 MiB of zeros gzips to ~64 KiB: small on the wire, huge inflated.
	bomb := gz(t, func(w io.Writer) {
		z := make([]byte, 1<<20)
		for i := 0; i < 64; i++ {
			w.Write(z)
		}
	})
	h["Content-Encoding"] = "gzip"
	w := post(in, p, h, bomb)
	if w.Code != 413 {
		t.Fatalf("bomb: %d", w.Code)
	}
	// An oversized event item (>1 MiB) inside an allowed body is 413 too.
	big := "{}\n{\"type\":\"event\"}\n{\"message\":\"" + strings.Repeat("a", 1<<20) + "\"}\n"
	zbig := gz(t, func(w io.Writer) { w.Write([]byte(big)) })
	if w := post(in, p, h, zbig); w.Code != 413 {
		t.Fatalf("big item: %d", w.Code)
	}
	if w := post(in, p, authHdr(keyA), []byte("not json")); w.Code != 400 {
		t.Fatalf("garbage: %d", w.Code)
	}
}

func TestIntakeGzipBody(t *testing.T) {
	in, q := newTestIntake()
	h := authHdr(keyA)
	h["Content-Encoding"] = "gzip"
	if w := post(in, "/api/"+projA+"/envelope/", h, gz(t, func(w io.Writer) { w.Write([]byte(evEnv)) })); w.Code != 200 || len(q.got) != 1 {
		t.Fatalf("%d %d", w.Code, len(q.got))
	}
}

func TestIntakeDropsNonEvents(t *testing.T) {
	in, q := newTestIntake()
	body := "{}\n{\"type\":\"transaction\"}\n{\"transaction\":\"t\"}\n{\"type\":\"session\"}\n{\"sid\":\"s\"}\n"
	if w := post(in, "/api/"+projA+"/envelope/", authHdr(keyA), []byte(body)); w.Code != 200 {
		t.Fatalf("%d", w.Code)
	}
	if len(q.got) != 0 {
		t.Fatal("enqueued non-event")
	}
	// debug/info are accepted but not forwarded
	if w := post(in, "/api/"+projA+"/store/", authHdr(keyA), []byte(`{"message":"m","level":"info"}`)); w.Code != 200 || len(q.got) != 0 {
		t.Fatalf("info: %d %d", w.Code, len(q.got))
	}
}

func TestIntakeScrubsBeforeEnqueue(t *testing.T) {
	in, q := newTestIntake()
	body := `{"message":"m","request":{"headers":{"Authorization":"Bearer SECRETVALUE"}}}`
	post(in, "/api/"+projA+"/store/", authHdr(keyA), []byte(body))
	if len(q.got) != 1 || bytes.Contains(q.got[0], []byte("SECRETVALUE")) {
		t.Fatalf("%q", q.got)
	}
	if !bytes.Contains(q.got[0], []byte(`"event_id"`)) {
		t.Fatalf("event_id not written back: %s", q.got[0])
	}
}

func TestIntakeIsolation(t *testing.T) {
	in, _ := newTestIntake()
	for i := 0; i < 60; i++ {
		post(in, "/api/"+projA+"/store/", authHdr(keyA), []byte(`{"message":"m"}`))
	}
	if w := post(in, "/api/"+projB+"/store/", authHdr(keyB), []byte(`{"message":"m"}`)); w.Code != 200 {
		t.Fatalf("B: %d", w.Code)
	}
}

func TestIntakeMisc(t *testing.T) {
	in, q := newTestIntake()
	if w := post(in, "/nope", nil, nil); w.Code != 404 {
		t.Fatalf("404: %d", w.Code)
	}
	// event_id is attacker-supplied: response must stay valid JSON.
	w := post(in, "/api/"+projA+"/store/", authHdr(keyA), []byte(`{"message":"m","event_id":"a\"b"}`))
	if w.Code != 200 || strings.TrimSpace(w.Body.String()) != `{"id":"a\"b"}` {
		t.Fatalf("%d %q", w.Code, w.Body.String())
	}
	q.full = true
	if w := post(in, "/api/"+projA+"/store/", authHdr(keyA), []byte(`{"message":"m"}`)); w.Code != 200 {
		t.Fatalf("full queue: %d", w.Code)
	}
	_, d := in.Counters.Snapshot()
	if d[appA]["buffer"] != 1 {
		t.Fatalf("%v", d)
	}
	in.SetConfig(false, nil)
	if w := post(in, "/api/"+projA+"/store/", authHdr(keyA), nil); w.Code != http.StatusServiceUnavailable {
		t.Fatalf("disabled: %d", w.Code)
	}
}

type failReader struct{ t *testing.T }

func (f failReader) Read([]byte) (int, error) {
	f.t.Helper()
	f.t.Error("body was read for an unknown app")
	return 0, io.EOF
}

func TestIntakeUnknownAppNotRead(t *testing.T) {
	in, _ := newTestIntake()
	r := httptest.NewRequest("POST", "/api/33333333-3333-3333-3333-333333333333/envelope/", failReader{t})
	w := httptest.NewRecorder()
	in.ServeHTTP(w, r)
	if w.Code != 401 {
		t.Fatalf("got %d", w.Code)
	}
	if _, d := in.Counters.Snapshot(); len(d) != 0 {
		t.Fatalf("counted: %v", d)
	}
}

func TestIntakeZeroLimitsUseDefaults(t *testing.T) {
	in, _ := newTestIntake(AppKey{AppID: appA, ProjectID: projA, PublicKey: keyA})
	if w := post(in, "/api/"+projA+"/store/", authHdr(keyA), []byte(`{"message":"m"}`)); w.Code != 200 {
		t.Fatalf("got %d", w.Code)
	}
}

func TestIntakeKeyBoundary(t *testing.T) {
	in, _ := newTestIntake()
	h := map[string]string{"X-Sentry-Auth": "Sentry xsentry_key=" + keyA}
	if w := post(in, "/api/"+projA+"/store/", h, []byte(`{"message":"m"}`)); w.Code != 401 {
		t.Fatalf("got %d", w.Code)
	}
}
