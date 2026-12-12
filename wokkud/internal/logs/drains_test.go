package logs

import (
	"bufio"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"wokku.cloud/wokkud/internal/control"
)

// testDrains skips the address guard (httptest listens on loopback) and trusts
// the test server's certificate. Production callers pass GuardedDialer.
func testDrains(srv *httptest.Server) *Drains {
	d := NewDrains(&net.Dialer{})
	d.tlsConf = &tls.Config{RootCAs: srv.Client().Transport.(*http.Transport).TLSClientConfig.RootCAs}
	return d
}

func line(i int, level string) Line {
	return Line{T: time.Date(2026, 12, 12, 1, 2, 3, 456789000, time.UTC), P: "web", C: "c1", S: "stdout", L: level, M: "hello " + strconv.Itoa(i)}
}

type post struct {
	lines       int
	contentType string
	auth        string
}

type recorder struct {
	mu    sync.Mutex
	posts []post
	got   chan struct{}
}

func (r *recorder) handler(w http.ResponseWriter, req *http.Request) {
	n := 0
	sc := bufio.NewScanner(req.Body)
	for sc.Scan() {
		var l Line
		if err := json.Unmarshal(sc.Bytes(), &l); err == nil {
			n++
		}
	}
	r.mu.Lock()
	r.posts = append(r.posts, post{n, req.Header.Get("Content-Type"), req.Header.Get("Authorization")})
	r.mu.Unlock()
	select {
	case r.got <- struct{}{}:
	default:
	}
}

func (r *recorder) total() (posts []post, lines int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, p := range r.posts {
		lines += p.lines
	}
	return append([]post(nil), r.posts...), lines
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if cond() {
			return
		}
	}
	t.Fatalf("timed out waiting for %s", what)
}

func TestHTTPSDrainBatches(t *testing.T) {
	rec := &recorder{got: make(chan struct{}, 1)}
	srv := httptest.NewTLSServer(http.HandlerFunc(rec.handler))
	defer srv.Close()
	d := testDrains(srv)
	defer d.Close()
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "d1", Kind: "https", URL: srv.URL + "/ingest", Token: "tok-123"}}})

	for i := 0; i < 600; i++ {
		d.Send("shop", line(i, "info"))
	}
	<-rec.got // first batch arrived; the buffer has room for the rest
	for i := 600; i < 1200; i++ {
		d.Send("shop", line(i, "info"))
	}
	waitFor(t, "1200 lines", func() bool { _, n := rec.total(); return n == 1200 })

	posts, _ := rec.total()
	if len(posts) < 3 {
		t.Fatalf("posts = %d, want >= 3", len(posts))
	}
	for _, p := range posts {
		if p.lines > 500 {
			t.Errorf("post with %d lines, want <= 500", p.lines)
		}
		if p.contentType != "application/x-ndjson" {
			t.Errorf("Content-Type = %q", p.contentType)
		}
		if p.auth != "Bearer tok-123" {
			t.Errorf("Authorization = %q", p.auth)
		}
	}
	st := d.Status()
	if len(st) != 1 || st[0].ID != "d1" || st[0].Dropped != 0 || st[0].LastSuccessAt.IsZero() || st[0].LastError != "" {
		t.Fatalf("status = %+v", st)
	}
}

func TestHTTPSDrainNoRedirect(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "http://169.254.169.254/", http.StatusFound)
	}))
	defer srv.Close()
	d := testDrains(srv)
	defer d.Close()
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "d1", Kind: "https", URL: srv.URL + "/?token=secret-q", Token: "secret-t"}}})
	d.Send("shop", line(1, ""))

	waitFor(t, "redirect error", func() bool { return d.Status()[0].LastError != "" })
	st := d.Status()[0]
	if !strings.Contains(st.LastError, "redirect") {
		t.Fatalf("LastError = %q, want it to mention the redirect", st.LastError)
	}
	if strings.Contains(st.LastError, "secret") {
		t.Fatalf("LastError leaks a secret: %q", st.LastError)
	}
	if st.Dropped != 1 || !st.LastSuccessAt.IsZero() {
		t.Fatalf("status = %+v, want 1 dropped and no success", st)
	}
}

func TestDrainSlowNeverBlocks(t *testing.T) {
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-time.After(10 * time.Second):
		case <-r.Context().Done():
		}
	}))
	srv.Config.ErrorLog = log.New(io.Discard, "", 0) // Close aborts a handshake mid-flight
	srv.StartTLS()
	defer srv.Close()
	d := testDrains(srv)
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "d1", Kind: "https", URL: srv.URL}}})

	start := time.Now()
	for i := 0; i < 10000; i++ {
		d.Send("shop", line(i, ""))
	}
	if el := time.Since(start); el > 100*time.Millisecond {
		t.Fatalf("10000 sends took %v, want < 100ms", el)
	}
	if st := d.Status()[0]; st.Dropped == 0 {
		t.Fatalf("Dropped = 0, want > 0")
	}
	closed := time.Now()
	d.Close() // aborts the in-flight POST
	if el := time.Since(closed); el > 2*time.Second {
		t.Fatalf("Close took %v", el)
	}
}

func TestSyslogFrame(t *testing.T) {
	got := string(syslogFrame("host1", "shop", line(1, "info")))
	msg := "<134>1 2026-12-12T01:02:03.456789Z host1 shop - - - hello 1"
	if want := fmt.Sprintf("%d %s", len(msg), msg); got != want {
		t.Fatalf("frame = %q, want %q", got, want)
	}
	for level, pri := range map[string]string{"error": "<131>", "fatal": "<131>", "warn": "<132>", "": "<134>"} {
		if f := string(syslogFrame("h", "a", line(1, level))); !strings.Contains(f, " "+pri+"1 ") {
			t.Errorf("level %q: frame %q, want priority %s", level, f, pri)
		}
	}
}

func TestSyslogDrainTLS(t *testing.T) {
	srv := httptest.NewUnstartedServer(nil)
	srv.StartTLS() // only for its certificate and client pool
	defer srv.Close()
	ln, err := tls.Listen("tcp", "127.0.0.1:0", srv.TLS)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	frames := make(chan string, 10)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		r := bufio.NewReader(c)
		for {
			ls, err := r.ReadString(' ')
			if err != nil {
				return
			}
			n, _ := strconv.Atoi(strings.TrimSpace(ls))
			buf := make([]byte, n)
			if _, err := io.ReadFull(r, buf); err != nil {
				return
			}
			frames <- string(buf)
		}
	}()

	d := testDrains(srv)
	defer d.Close()
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "s1", Kind: "syslog", URL: "syslog+tls://" + ln.Addr().String()}}})
	d.Send("shop", line(1, "error"))
	d.Send("shop", line(2, "warn"))
	for _, want := range []string{"<131>1 ", "<132>1 "} {
		select {
		case f := <-frames:
			if !strings.HasPrefix(f, want) || !strings.Contains(f, " shop - - - hello ") {
				t.Fatalf("frame = %q, want prefix %q", f, want)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("no syslog frame received")
		}
	}
	waitFor(t, "syslog success", func() bool { return !d.Status()[0].LastSuccessAt.IsZero() })
}

func TestConfigureReplaces(t *testing.T) {
	rec := &recorder{got: make(chan struct{}, 1)}
	srv := httptest.NewTLSServer(http.HandlerFunc(rec.handler))
	defer srv.Close()
	d := testDrains(srv)
	defer d.Close()
	cfg := map[string][]control.DrainConfig{"shop": {{ID: "d1", Kind: "https", URL: srv.URL}}}
	d.Configure(cfg)
	d.Send("shop", line(1, ""))
	<-rec.got
	if posts, _ := rec.total(); posts[0].auth != "" {
		t.Fatalf("Authorization sent without a token: %q", posts[0].auth)
	}

	before := d.drains["d1"]
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "d1", Kind: "https", URL: srv.URL}}})
	if d.drains["d1"] != before {
		t.Fatal("unchanged drain was restarted")
	}

	d.Configure(map[string][]control.DrainConfig{})
	if st := d.Status(); len(st) != 0 {
		t.Fatalf("status after removal = %+v", st)
	}
	select {
	case <-before.done:
	case <-time.After(2 * time.Second):
		t.Fatal("removed drain's worker did not exit")
	}
	d.Send("shop", line(2, ""))
	time.Sleep(1200 * time.Millisecond) // longer than one flush interval
	if _, n := rec.total(); n != 1 {
		t.Fatalf("removed drain still delivered: %d lines", n)
	}
}

func TestSyslogCloseUnblocksStuckWrite(t *testing.T) {
	srv := httptest.NewUnstartedServer(nil)
	srv.StartTLS()
	defer srv.Close()
	ln, err := tls.Listen("tcp", "127.0.0.1:0", srv.TLS)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	handshook := make(chan net.Conn, 1)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		c.(*tls.Conn).Handshake()
		handshook <- c // never read: the client's writes back up
	}()

	d := testDrains(srv)
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "s1", Kind: "syslog", URL: "syslog+tls://" + ln.Addr().String()}}})
	big := strings.Repeat("x", MaxLineBytes)
	for i := 0; i < drainBuffer; i++ {
		d.Send("shop", Line{M: big})
	}
	var c net.Conn
	select {
	case c = <-handshook:
		defer c.Close()
	case <-time.After(5 * time.Second):
		t.Fatal("no connection")
	}
	time.Sleep(300 * time.Millisecond) // let the worker block in Write
	start := time.Now()
	d.Close()
	if el := time.Since(start); el > time.Second {
		t.Fatalf("Close took %v with a stuck write", el)
	}
}

func TestNewDrainsNilDialerIsGuarded(t *testing.T) {
	hit := false
	srv := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { hit = true }))
	defer srv.Close()
	d := NewDrains(nil)
	d.tlsConf = &tls.Config{RootCAs: srv.Client().Transport.(*http.Transport).TLSClientConfig.RootCAs} // cert trust only
	defer d.Close()
	d.Configure(map[string][]control.DrainConfig{"shop": {{ID: "d1", Kind: "https", URL: srv.URL}}})
	d.Send("shop", line(1, ""))
	waitFor(t, "an error", func() bool { return d.Status()[0].LastError != "" })
	if e := d.Status()[0].LastError; !strings.Contains(e, "blocked") {
		t.Fatalf("LastError = %q, want blocked", e)
	}
	if hit {
		t.Fatal("request reached a loopback server")
	}
}

func TestLastErrorTruncationValidUTF8(t *testing.T) {
	dr := &drain{}
	dr.fail(fmt.Errorf("x%s", strings.Repeat("é", maxErrLen)), 0) // 'x' shifts runes off even byte offsets
	if !utf8.ValidString(dr.lastErr) || len(dr.lastErr) > maxErrLen || len(dr.lastErr) < maxErrLen-utf8.UTFMax {
		t.Fatalf("lastErr invalid or wrong length (%d bytes): %q", len(dr.lastErr), dr.lastErr)
	}
}
