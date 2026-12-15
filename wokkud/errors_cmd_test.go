package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"wokku.cloud/wokkud/internal/config"
	"wokku.cloud/wokkud/internal/control"
	errintake "wokku.cloud/wokkud/internal/errors"
)

const (
	errApp = "11111111-1111-1111-1111-111111111111"
	errKey = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	errPID = "7"
	errEnv = "{\"event_id\":\"e1\"}\n{\"type\":\"event\"}\n{\"message\":\"boom\",\"level\":\"error\"}\n"
)

type fakeCP struct {
	mu     sync.Mutex
	events []string
	status []string
}

func (f *fakeCP) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/agent/errors/config", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("ETag", `"v1"`)
		io.WriteString(w, `{"enabled":true,"apps":[{"app_id":"`+errApp+`","project_id":`+errPID+`,"public_key":"`+errKey+`","per_second":10,"burst":50}]}`)
	})
	mux.HandleFunc("/api/v1/agent/errors/events", func(w http.ResponseWriter, r *http.Request) {
		zr, _ := gzip.NewReader(r.Body)
		b, _ := io.ReadAll(zr)
		f.mu.Lock()
		f.events = append(f.events, string(b))
		f.mu.Unlock()
	})
	mux.HandleFunc("/api/v1/agent/errors/status", func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		f.mu.Lock()
		f.status = append(f.status, string(b))
		f.mu.Unlock()
	})
	return mux
}

func (f *fakeCP) got() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.events...)
}

func startErrors(t *testing.T, flush time.Duration) (addr string, cp *fakeCP, cancel context.CancelFunc, done chan error) {
	t.Helper()
	cp = &fakeCP{}
	srv := httptest.NewServer(cp.handler())
	t.Cleanup(srv.Close)
	l, _ := net.Listen("tcp", "127.0.0.1:0")
	addr = l.Addr().String()
	l.Close()
	ctx, cancel := context.WithCancel(context.Background())
	done = make(chan error, 1)
	opts := errorsOpts{Addr: addr, Flush: flush, Config: 20 * time.Millisecond, Status: 50 * time.Millisecond, Watch: 10 * time.Millisecond}
	go func() {
		done <- runErrorsOpts(ctx, config.Config{URL: srv.URL, Token: "t"}, control.New(srv.URL, "t", "test"), opts)
	}()
	// wait for config to enable intake
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		resp, err := http.Post("http://"+addr+"/api/"+errPID+"/envelope/?sentry_key="+errKey, "application/x-sentry-envelope", strings.NewReader("{}"))
		if err == nil {
			resp.Body.Close()
			if resp.StatusCode != 503 {
				return
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("intake never became ready")
	return
}

func sendEnv(t *testing.T, addr string) {
	t.Helper()
	resp, err := http.Post("http://"+addr+"/api/"+errPID+"/envelope/?sentry_key="+errKey, "application/x-sentry-envelope", strings.NewReader(errEnv))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("post: %v %v", err, resp)
	}
	resp.Body.Close()
}

func TestRunErrorsEndToEnd(t *testing.T) {
	addr, cp, cancel, done := startErrors(t, 30*time.Millisecond)
	sendEnv(t, addr)
	deadline := time.Now().Add(3 * time.Second)
	for len(cp.got()) == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	evs := cp.got()
	if len(evs) == 0 || !strings.Contains(evs[0], `"app_id":"`+errApp+`"`) || !strings.Contains(evs[0], "boom") {
		t.Fatalf("control plane got %v", evs)
	}
	for time.Now().Before(deadline) { // status carries the accepted count
		cp.mu.Lock()
		n := len(cp.status)
		ok := n > 0 && strings.Contains(strings.Join(cp.status, ""), errApp)
		cp.mu.Unlock()
		if ok {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.Join(func() []string { cp.mu.Lock(); defer cp.mu.Unlock(); return cp.status }(), ""), errApp) {
		t.Fatal("no status with accepted app")
	}
}

func TestRunErrorsFlushesOnShutdown(t *testing.T) {
	addr, cp, cancel, done := startErrors(t, time.Hour) // timer never fires
	sendEnv(t, addr)
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if evs := cp.got(); len(evs) != 1 || !strings.Contains(evs[0], "boom") {
		t.Fatalf("final flush: %v", evs)
	}
}

func TestLimitInflight(t *testing.T) {
	release := make(chan struct{})
	entered := make(chan struct{}, 8)
	h := limitInflight(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		entered <- struct{}{}
		<-release
	}), 8)
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("POST", "/", bytes.NewReader(nil)))
		}()
	}
	for i := 0; i < 8; i++ {
		<-entered
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest("POST", "/", nil))
	if w.Code != 503 {
		t.Fatalf("9th request: %d", w.Code)
	}
	close(release)
	wg.Wait()
}

func TestPostErrorsStatusKeepsCountsOnFailure(t *testing.T) {
	c := &errintake.Counters{}
	q := errintake.NewQueue(10, 1<<20)
	c.Add(map[string]int{"a": 2}, map[string]map[string]int{"a": {"rate": 1}})
	q.Enqueue("a", []byte(`{bad`)) // counted as an upstream drop
	var sent []control.ErrorsStatus
	fail := true
	post := func(s control.ErrorsStatus) error {
		if fail {
			return errors.New("down")
		}
		sent = append(sent, s)
		return nil
	}
	postErrorsStatus(c, q, post)
	fail = false
	c.Add(map[string]int{"a": 3}, map[string]map[string]int{"a": {"rate": 4}})
	q.Enqueue("a", []byte(`{bad`))
	postErrorsStatus(c, q, post)
	if len(sent) != 1 {
		t.Fatalf("posts=%d", len(sent))
	}
	s := sent[0]
	if s.Accepted["a"] != 5 || s.Dropped["a"]["rate"] != 5 || s.Dropped["_host"]["upstream"] != 2 {
		t.Fatalf("status %+v", s)
	}
}
