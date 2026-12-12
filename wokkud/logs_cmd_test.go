package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/docker/docker/api/types/container"
	"github.com/docker/docker/api/types/events"
	"github.com/docker/docker/pkg/stdcopy"

	"wokku.cloud/wokkud/internal/config"
	"wokku.cloud/wokkud/internal/control"
	"wokku.cloud/wokkud/internal/logs"
)

// oneShotDocker has one running app container whose log stream is n lines
// stamped at read time, then EOF.
type oneShotDocker struct{ n int }

func (d oneShotDocker) ContainerList(context.Context, container.ListOptions) ([]container.Summary, error) {
	return []container.Summary{{ID: "c1", State: container.StateRunning}}, nil
}

func (d oneShotDocker) ContainerInspect(context.Context, string) (container.InspectResponse, error) {
	return container.InspectResponse{
		ContainerJSONBase: &container.ContainerJSONBase{ID: "c1", Name: "/shop-web-1", State: &container.State{}},
		Config:            &container.Config{Labels: map[string]string{"wokku.app": "shop", "wokku.process": "web"}},
	}, nil
}

func (d oneShotDocker) ContainerLogs(context.Context, string, container.LogsOptions) (io.ReadCloser, error) {
	var buf bytes.Buffer
	out := stdcopy.NewStdWriter(&buf, stdcopy.Stdout)
	now := time.Now().UTC()
	for i := 0; i < d.n; i++ {
		fmt.Fprintf(out, "%s line %d\n", now.Add(time.Duration(i)*time.Millisecond).Format(time.RFC3339Nano), i)
	}
	return io.NopCloser(&buf), nil
}

func (d oneShotDocker) Events(context.Context, events.ListOptions) (<-chan events.Message, <-chan error) {
	return make(chan events.Message), make(chan error)
}

func TestRunLogsShutdownFlushes(t *testing.T) {
	root := t.TempDir()
	t.Setenv("WOKKUD_LOGS_DIR", root)
	log.SetOutput(io.Discard)
	defer log.SetOutput(os.Stderr)
	var mu sync.Mutex
	var got []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/agent/logs/config":
			w.Header().Set("ETag", `"v1"`)
			w.Write([]byte(`{"apps":{"shop":{"retention_days":7,"rate_limit":200,"burst":2000,"drains":[]}}}`))
		case "/api/v1/agent/logs/blocks":
			zr, err := gzip.NewReader(r.Body)
			if err != nil {
				http.Error(w, err.Error(), 400)
				return
			}
			raw, _ := io.ReadAll(zr)
			mu.Lock()
			for _, l := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
				var ln logs.Line
				json.Unmarshal([]byte(l), &ln)
				got = append(got, ln.M)
			}
			mu.Unlock()
			w.WriteHeader(201)
		default:
			w.WriteHeader(204)
		}
	}))
	defer srv.Close()

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	cfg := config.Config{URL: srv.URL, Token: "tok"}
	go func() { done <- runLogs(ctx, cfg, control.New(srv.URL, "tok", "test"), oneShotDocker{n: 50}) }()

	// The follower saves its cursor when the stream ends: all 50 lines are buffered.
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Stat(filepath.Join(root, ".cursors", "c1")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("collector never read the container")
		}
		time.Sleep(20 * time.Millisecond)
	}
	mu.Lock()
	early := len(got)
	mu.Unlock()
	if early != 0 {
		t.Fatalf("uploaded %d lines before shutdown; the test must prove the shutdown flush", early)
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("runLogs: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("runLogs did not return after cancel")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(got) != 50 || got[0] != "line 0" || got[49] != "line 49" {
		t.Fatalf("uploaded %d lines: %v", len(got), got)
	}
	if ok, _ := filepath.Glob(filepath.Join(root, "shop", "*", "*.ok")); len(ok) != 1 {
		t.Fatalf("want 1 uploaded block marker, got %v", ok)
	}
}

// runLogs's drains refuse internal destinations, the host's own IPs and the
// control plane's IPs.
func TestLogDrainsAreGuarded(t *testing.T) {
	hit := false
	srv := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { hit = true }))
	defer srv.Close()
	d := newLogDrains(srv.URL)
	defer d.Close()
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "d1", Kind: "https", URL: srv.URL}}})
	d.Send("shop", logs.Line{T: time.Now(), M: "x"})
	deadline := time.Now().Add(5 * time.Second)
	for d.Status()[0].LastError == "" && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if e := d.Status()[0].LastError; !strings.Contains(e, "blocked") {
		t.Fatalf("LastError = %q, want blocked", e)
	}
	if hit {
		t.Fatal("drain reached a loopback server")
	}
}

func TestDrainGuardExtraHasOwnAndControlPlaneIPs(t *testing.T) {
	extra := drainGuardExtra("https://203.0.113.7:8443")()
	has := func(a netip.Addr) bool {
		for _, e := range extra {
			if e == a {
				return true
			}
		}
		return false
	}
	if !has(netip.MustParseAddr("203.0.113.7")) {
		t.Fatalf("control-plane IP missing from %v", extra)
	}
	addrs, _ := net.InterfaceAddrs()
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok {
			ip, _ := netip.AddrFromSlice(n.IP)
			if !has(ip.Unmap()) {
				t.Fatalf("own IP %s missing from %v", ip, extra)
			}
		}
	}
}
