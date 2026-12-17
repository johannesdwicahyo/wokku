package probe

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func portOf(t *testing.T, s *httptest.Server) int {
	_, p, _ := net.SplitHostPort(s.Listener.Addr().String())
	n, _ := strconv.Atoi(p)
	return n
}

func TestAutoPassesOnAnyStatus(t *testing.T) {
	for _, code := range []int{500, 404} {
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(code) }))
		ok, line := Check(context.Background(), Opts{Port: portOf(t, s), Mode: "auto"})
		s.Close()
		if !ok {
			t.Fatalf("%d: want ok, got %q", code, line)
		}
	}
}

func TestAutoFailsWhenNothingListens(t *testing.T) {
	s := httptest.NewServer(http.NotFoundHandler())
	port := portOf(t, s)
	s.Close()
	ok, line := Check(context.Background(), Opts{Port: port, Mode: "auto"})
	if ok || !strings.HasPrefix(line, "no answer on port ") || !strings.Contains(line, "(connection refused)") {
		t.Fatalf("got %v %q", ok, line)
	}
}

func TestPathModeRequires2xx3xx(t *testing.T) {
	hits := 0
	code := 503
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/elsewhere" {
			hits++
		}
		if code == 302 {
			http.Redirect(w, r, "/elsewhere", 302)
			return
		}
		w.WriteHeader(code)
	}))
	defer s.Close()
	o := Opts{Port: portOf(t, s), Mode: "path", Path: "/up"}
	if ok, line := Check(context.Background(), o); ok || line != "GET /up returned 503" {
		t.Fatalf("got %v %q", ok, line)
	}
	code = 302
	if ok, line := Check(context.Background(), o); !ok || hits != 0 {
		t.Fatalf("redirect: ok=%v line=%q hits=%d", ok, line, hits)
	}
}

func TestSendsHostAndProto(t *testing.T) {
	var host, proto, ua string
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host, proto, ua = r.Host, r.Header.Get("X-Forwarded-Proto"), r.Header.Get("User-Agent")
	}))
	defer s.Close()
	Check(context.Background(), Opts{Port: portOf(t, s), Mode: "auto", Host: "shop.example.com"})
	if host != "shop.example.com" || proto != "https" || ua != "wokku-health" {
		t.Fatalf("got %q %q %q", host, proto, ua)
	}
}

func TestTimeoutIsNoAnswer(t *testing.T) {
	old := timeout
	timeout = 100 * time.Millisecond
	defer func() { timeout = old }()
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { time.Sleep(500 * time.Millisecond) }))
	defer s.Close()
	ok, line := Check(context.Background(), Opts{Port: portOf(t, s), Mode: "auto"})
	if ok || !strings.Contains(line, "(timeout)") {
		t.Fatalf("got %v %q", ok, line)
	}
}

func TestInstallAtomic(t *testing.T) {
	d := t.TempDir()
	src := filepath.Join(d, "src")
	os.WriteFile(src, []byte("bytes"), 0o600)
	dir := filepath.Join(d, "out")
	os.Mkdir(dir, 0o755)
	for i := 0; i < 2; i++ {
		if err := Install(src, dir); err != nil {
			t.Fatal(err)
		}
	}
	es, _ := os.ReadDir(dir)
	if len(es) != 1 || es[0].Name() != "wokku-probe" {
		t.Fatalf("entries: %v", es)
	}
	fi, _ := os.Stat(filepath.Join(dir, "wokku-probe"))
	b, _ := os.ReadFile(filepath.Join(dir, "wokku-probe"))
	if fi.Mode().Perm() != 0o755 || string(b) != "bytes" {
		t.Fatalf("mode %v content %q", fi.Mode(), b)
	}
}

func TestNetnsArgs(t *testing.T) {
	got := strings.Join(netnsArgs(42, Opts{Port: 3000, Mode: "path", Path: "/up", Host: "a.wokku.app"}), " ")
	if want := "-t 42 -n " + Dir + "/wokku-probe probe --port 3000 --mode path --path /up --host a.wokku.app"; got != want {
		t.Fatalf("got %q", got)
	}
	if got := strings.Join(netnsArgs(1, Opts{Port: 80, Mode: "auto"}), " "); strings.Contains(got, "--path") || strings.Contains(got, "--host") {
		t.Fatalf("auto without host: %q", got)
	}
}

func TestClassify(t *testing.T) {
	exitCode := func(n int) error {
		return exec.Command("sh", "-c", "exit "+strconv.Itoa(n)).Run()
	}
	if ok, _, err := classify("", nil, nil); !ok || err != nil {
		t.Fatal("exit 0 must be ok")
	}
	for _, line := range []string{"no answer on port 3000 (connection refused)", "GET /up returned 503"} {
		if ok, got, err := classify(line+"\n", exitCode(1), nil); ok || got != line || err != nil {
			t.Fatalf("%q: ok=%v line=%q err=%v", line, ok, got, err)
		}
	}
	for name, c := range map[string]struct {
		out string
		err error
	}{
		"nsenter pid gone":     {"nsenter: cannot open /proc/42/ns/net: No such file or directory", exitCode(1)},
		"binary missing":       {"nsenter: failed to execute /var/lib/wokkud/probe/wokku-probe: No such file or directory", exitCode(127)},
		"usage text":           {"flag provided but not defined: -x\nUsage of probe:", exitCode(1)},
		"probe line, odd exit": {"GET /up returned 503", exitCode(2)},
		"not started":          {"", errors.New("exec: \"nsenter\": executable file not found in $PATH")},
	} {
		if ok, _, err := classify(c.out, c.err, nil); ok || err == nil {
			t.Fatalf("%s: want error, got ok=%v err=%v", name, ok, err)
		}
	}
	if _, _, err := classify("GET /up returned 503", exitCode(1), context.DeadlineExceeded); err == nil {
		t.Fatal("ctx timeout must be an error")
	}
}
