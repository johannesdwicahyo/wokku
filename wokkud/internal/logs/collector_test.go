package logs

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/containerd/errdefs"
	"github.com/docker/docker/api/types/container"
	"github.com/docker/docker/api/types/events"
	"github.com/docker/docker/pkg/stdcopy"
)

type fakeCtr struct {
	labels  map[string]string
	tty     bool
	start   time.Time // State.StartedAt; zero = long before t0
	stopped bool
	fail    int    // ContainerLogs calls that error before succeeding
	logs    []byte // raw stream returned by ContainerLogs (then EOF)
}

type fakeDocker struct {
	mu     sync.Mutex
	ctrs   map[string]*fakeCtr
	listed []string // ids returned by ContainerList
	since  map[string]string
	follow map[string]bool
	logged map[string]int // ContainerLogs calls per id
	evs    chan events.Message
	errs   chan error
	lists  int
}

func newFake() *fakeDocker {
	return &fakeDocker{ctrs: map[string]*fakeCtr{}, since: map[string]string{}, follow: map[string]bool{}, logged: map[string]int{}, evs: make(chan events.Message)}
}

func (f *fakeDocker) ContainerList(ctx context.Context, _ container.ListOptions) ([]container.Summary, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lists++
	var out []container.Summary
	for _, id := range f.listed {
		st := container.StateRunning
		if f.ctrs[id].stopped {
			st = container.StateExited
		}
		out = append(out, container.Summary{ID: id, State: st})
	}
	return out, nil
}

func (f *fakeDocker) ContainerInspect(ctx context.Context, id string) (container.InspectResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	c := f.ctrs[id]
	if c == nil {
		return container.InspectResponse{}, fmt.Errorf("no such container: %w", errdefs.ErrNotFound)
	}
	return container.InspectResponse{
		ContainerJSONBase: &container.ContainerJSONBase{ID: id, Name: "/" + id + "-name",
			State: &container.State{StartedAt: c.start.Format(time.RFC3339Nano)}},
		Config: &container.Config{Labels: c.labels, Tty: c.tty},
	}, nil
}

func (f *fakeDocker) ContainerLogs(ctx context.Context, id string, o container.LogsOptions) (io.ReadCloser, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.since[id] = o.Since
	f.follow[id] = o.Follow
	f.logged[id]++
	if c := f.ctrs[id]; c.fail > 0 {
		c.fail--
		return nil, errors.New("daemon hiccup")
	}
	return io.NopCloser(bytes.NewReader(f.ctrs[id].logs)), nil
}

func (f *fakeDocker) Events(ctx context.Context, _ events.ListOptions) (<-chan events.Message, <-chan error) {
	if f.errs != nil {
		return f.evs, f.errs
	}
	return f.evs, make(chan error)
}

func (f *fakeDocker) calls(id string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.logged[id]
}

type fakeSink struct {
	mu    sync.Mutex
	lines []Line
}

func (s *fakeSink) Send(app string, l Line) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lines = append(s.lines, l)
}

func (s *fakeSink) n() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.lines)
}

func ts(t time.Time) string { return t.Format(time.RFC3339Nano) }

func raw(lines ...string) []byte { return []byte(strings.Join(lines, "\n") + "\n") }

func muxed(frames ...[2]string) []byte { // {stream, payload}
	var b bytes.Buffer
	for _, fr := range frames {
		std := stdcopy.Stdout
		if fr[0] == "stderr" {
			std = stdcopy.Stderr
		}
		stdcopy.NewStdWriter(&b, std).Write([]byte(fr[1]))
	}
	return b.Bytes()
}

var shopWeb = map[string]string{"wokku.app": "shop", "wokku.process": "web"}

type harness struct {
	root, cursors string
	d             *fakeDocker
	w             *Writer
	lim           *Limiter
	sink          *fakeSink
	c             *Collector
}

func newHarness(t *testing.T, root string, burst int) *harness {
	h := &harness{root: root, cursors: filepath.Join(root, ".cursors"), d: newFake(), sink: &fakeSink{}}
	h.w = NewWriter(root, func() time.Time { return t0 })
	h.lim = NewLimiter(0, burst, func() time.Time { return t0 })
	h.c = NewCollector(h.d, h.w, h.lim, h.sink, h.cursors)
	h.c.now = func() time.Time { return t0 } // collector starts at t0; test lines are at/after it
	h.c.retryMin = time.Millisecond
	log.SetOutput(io.Discard)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	return h
}

// run starts the collector, waits until cond holds, then stops it and waits for Run to return.
func (h *harness) run(t *testing.T, cond func() bool) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { h.c.Run(ctx); close(done) }()
	deadline := time.Now().Add(3 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			cancel()
			<-done
			t.Fatal("condition not met")
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	<-done
}

func (h *harness) written(t *testing.T) []Line {
	t.Helper()
	h.w.CloseAll()
	var out []Line
	files, _ := filepath.Glob(filepath.Join(h.root, "*", "*", "*.ndjson.gz"))
	for _, p := range files {
		f, _ := os.Open(p)
		zr, err := gzip.NewReader(f)
		if err != nil {
			t.Fatal(err)
		}
		dec := json.NewDecoder(zr)
		for {
			var l Line
			if dec.Decode(&l) != nil {
				break
			}
			out = append(out, l)
		}
		f.Close()
	}
	return out
}

func TestCollectorOnlyLabelled(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	h.d.ctrs["app1"] = &fakeCtr{labels: shopWeb, tty: true, logs: raw(ts(t0) + " hello")}
	h.d.ctrs["db1"] = &fakeCtr{labels: map[string]string{"com.example": "x"}, tty: true, logs: raw(ts(t0) + " pg")}
	h.d.ctrs["bad1"] = &fakeCtr{labels: map[string]string{"wokku.app": "../etc"}, tty: true, logs: raw(ts(t0) + " x")}
	h.d.listed = []string{"app1", "db1", "bad1"}
	h.run(t, func() bool { return h.sink.n() == 1 })
	if h.d.calls("db1") != 0 || h.d.calls("bad1") != 0 {
		t.Fatal("followed an unlabelled/unsafe container")
	}
	ls := h.written(t)
	if len(ls) != 1 || ls[0].M != "hello" || ls[0].P != "web" || ls[0].C != "app1-name" || !ls[0].T.Equal(t0) {
		t.Fatalf("%+v", ls)
	}
}

func TestCollectorDemuxesStreams(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	h.d.ctrs["m1"] = &fakeCtr{labels: shopWeb, logs: muxed(
		[2]string{"stdout", ts(t0) + " out one\n"},
		[2]string{"stderr", ts(t0.Add(time.Second)) + " err one\n"},
	)}
	h.d.ctrs["t1"] = &fakeCtr{labels: map[string]string{"wokku.app": "shop", "wokku.run": "true"}, tty: true,
		logs: raw(ts(t0.Add(2*time.Second)) + " tty line")}
	h.d.listed = []string{"m1", "t1"}
	h.run(t, func() bool { return h.sink.n() == 3 })
	got := map[string]Line{}
	for _, l := range h.written(t) {
		got[l.M] = l
	}
	if got["out one"].S != "stdout" || got["err one"].S != "stderr" || got["tty line"].S != "stdout" {
		t.Fatalf("%+v", got)
	}
	if got["tty line"].P != "run" {
		t.Fatalf("run process: %+v", got["tty line"])
	}
}

func TestCollectorCursorResume(t *testing.T) {
	root := t.TempDir()
	t1, t2, t3, t4 := t0.Add(100*time.Millisecond), t0.Add(200*time.Millisecond), t0.Add(1300*time.Millisecond), t0.Add(2*time.Second)
	h := newHarness(t, root, 100)
	h.d.ctrs["c1"] = &fakeCtr{labels: shopWeb, tty: true, logs: raw(ts(t1)+" a", ts(t2)+" b", ts(t3)+" c")}
	h.d.listed = []string{"c1"}
	h.run(t, func() bool { return h.sink.n() == 3 })
	h.w.CloseAll()
	b, err := os.ReadFile(filepath.Join(h.cursors, "c1"))
	if err != nil || string(b) != ts(t3) {
		t.Fatalf("cursor %q err=%v", b, err)
	}

	root2 := t.TempDir()
	h2 := newHarness(t, root2, 100)
	h2.cursors = h.cursors
	h2.c = NewCollector(h2.d, h2.w, h2.lim, h2.sink, h.cursors)
	h2.c.now = h.c.now
	h2.d.ctrs["c1"] = &fakeCtr{labels: shopWeb, tty: true, logs: raw(ts(t2)+" b", ts(t3)+" c", ts(t4)+" d")}
	h2.d.listed = []string{"c1"}
	h2.run(t, func() bool { return h2.d.calls("c1") == 1 && h2.sink.n() == 1 })
	ls := h2.written(t)
	if len(ls) != 1 || ls[0].M != "d" {
		t.Fatalf("%+v", ls)
	}
	sec, err := strconv.ParseInt(h2.d.since["c1"], 10, 64)
	if err != nil || time.Unix(sec, 0).After(t3) {
		t.Fatalf("since %q", h2.d.since["c1"])
	}
}

func TestCollectorRateLimited(t *testing.T) {
	h := newHarness(t, t.TempDir(), 5)
	var ls []string
	for i := 0; i < 10; i++ {
		ls = append(ls, ts(t0.Add(time.Duration(i)*time.Millisecond))+" x")
	}
	h.d.ctrs["c1"] = &fakeCtr{labels: shopWeb, tty: true, logs: raw(ls...)}
	h.d.listed = []string{"c1"}
	last := ts(t0.Add(9 * time.Millisecond))
	h.run(t, func() bool { // all 10 processed once the cursor reaches the last line
		b, _ := os.ReadFile(filepath.Join(h.cursors, "c1"))
		return string(b) == last
	})
	if err := h.c.DropMarkers(); err != nil {
		t.Fatal(err)
	}
	got := h.written(t)
	if h.sink.n() != 5 || len(got) != 6 {
		t.Fatalf("sink=%d written=%d", h.sink.n(), len(got))
	}
	var markers []Line
	for _, l := range got {
		if strings.HasPrefix(l.M, "[wokku]") {
			markers = append(markers, l)
		}
	}
	if len(markers) != 1 || markers[0].M != "[wokku] dropped 5 lines (rate limit)" || markers[0].L != "warn" || markers[0].S != "stderr" {
		t.Fatalf("%+v", markers)
	}
}

func TestCollectorNewContainerFromEvents(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	h.d.ctrs["n1"] = &fakeCtr{labels: shopWeb, tty: true, logs: raw(ts(t0) + " fresh")}
	go func() {
		h.d.evs <- events.Message{Type: events.ContainerEventType, Action: events.ActionStart, Actor: events.Actor{ID: "n1"}}
	}()
	h.run(t, func() bool { return h.sink.n() == 1 })
	if ls := h.written(t); len(ls) != 1 || ls[0].M != "fresh" {
		t.Fatalf("%+v", ls)
	}
}

func TestCollectorDestroyRemovesCursor(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	h.d.ctrs["c1"] = &fakeCtr{labels: shopWeb, tty: true, logs: raw(ts(t0) + " a")}
	h.d.listed = []string{"c1"}
	cur := filepath.Join(h.cursors, "c1")
	go func() {
		for {
			if _, err := os.Stat(cur); err == nil {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		h.d.evs <- events.Message{Type: events.ContainerEventType, Action: events.ActionDestroy, Actor: events.Actor{ID: "c1"}}
	}()
	h.run(t, func() bool {
		_, err := os.Stat(cur)
		return h.sink.n() == 1 && os.IsNotExist(err)
	})
}

func TestCollectorLongLineBounded(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	big := strings.Repeat("y", 200<<10)
	h.d.ctrs["c1"] = &fakeCtr{labels: shopWeb, tty: true, logs: raw(ts(t0)+" "+big, ts(t0.Add(time.Second))+" after")}
	h.d.listed = []string{"c1"}
	h.run(t, func() bool { return h.sink.n() == 2 })
	ls := h.written(t)
	if len(ls) != 2 || !strings.HasSuffix(ls[0].M, truncSuffix) || ls[1].M != "after" {
		t.Fatalf("got %d lines", len(ls))
	}
}

func TestCollectorEventsErrorRelists(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	h.c.backoff = time.Millisecond
	h.d.errs = make(chan error, 1)
	h.d.errs <- io.ErrUnexpectedEOF
	h.run(t, func() bool {
		h.d.mu.Lock()
		defer h.d.mu.Unlock()
		return h.d.lists >= 2
	})
}

func TestCollectorNoCursorSkipsHistory(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	h.d.ctrs["c1"] = &fakeCtr{labels: shopWeb, tty: true, start: t0.Add(-time.Hour),
		logs: raw(ts(t0.Add(-time.Minute))+" old", ts(t0.Add(-time.Millisecond))+" older", ts(t0)+" at", ts(t0.Add(time.Second))+" new")}
	h.d.listed = []string{"c1"}
	h.run(t, func() bool { return h.sink.n() == 2 })
	ls := h.written(t)
	if len(ls) != 2 || ls[0].M != "at" || ls[1].M != "new" {
		t.Fatalf("%+v", ls)
	}
	if want := strconv.FormatInt(t0.Unix(), 10); h.d.since["c1"] != want {
		t.Fatalf("since %q want %q", h.d.since["c1"], want)
	}
}

func TestCollectorNoCursorNewContainerFromStart(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	st := t0.Add(5 * time.Second)
	h.d.ctrs["n1"] = &fakeCtr{labels: shopWeb, tty: true, start: st,
		logs: raw(ts(st)+" boot", ts(st.Add(time.Millisecond))+" ready")}
	go func() {
		h.d.evs <- events.Message{Type: events.ContainerEventType, Action: events.ActionStart, Actor: events.Actor{ID: "n1"}}
	}()
	h.run(t, func() bool { return h.sink.n() == 2 })
	if ls := h.written(t); len(ls) != 2 {
		t.Fatalf("%+v", ls)
	}
	if want := strconv.FormatInt(st.Unix(), 10); h.d.since["n1"] != want {
		t.Fatalf("since %q want %q", h.d.since["n1"], want)
	}
}

func TestCollectorRetriesAfterTransientLogsError(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	h.d.ctrs["c1"] = &fakeCtr{labels: shopWeb, tty: true, fail: 2, logs: raw(ts(t0) + " later")}
	h.d.listed = []string{"c1"}
	h.run(t, func() bool { return h.sink.n() == 1 })
	if h.d.calls("c1") != 3 {
		t.Fatalf("calls %d", h.d.calls("c1"))
	}
}

func TestCollectorDrainsStoppedWithCursor(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	os.MkdirAll(h.cursors, 0o755)
	os.WriteFile(filepath.Join(h.cursors, "s1"), []byte(ts(t0.Add(-time.Hour))), 0o644)
	h.d.ctrs["s1"] = &fakeCtr{labels: shopWeb, tty: true, stopped: true,
		logs: raw(ts(t0.Add(-2*time.Hour))+" shipped", ts(t0.Add(-time.Minute))+" tail")}
	h.d.ctrs["s2"] = &fakeCtr{labels: shopWeb, tty: true, stopped: true, logs: raw(ts(t0) + " no cursor")}
	h.d.listed = []string{"s1", "s2"}
	h.run(t, func() bool { return h.sink.n() == 1 })
	ls := h.written(t)
	if len(ls) != 1 || ls[0].M != "tail" {
		t.Fatalf("%+v", ls)
	}
	h.d.mu.Lock()
	defer h.d.mu.Unlock()
	if h.d.follow["s1"] || h.d.logged["s2"] != 0 {
		t.Fatalf("follow=%v s2 calls=%d", h.d.follow["s1"], h.d.logged["s2"])
	}
}

func TestCollectorSweepsOrphanCursors(t *testing.T) {
	h := newHarness(t, t.TempDir(), 100)
	os.MkdirAll(h.cursors, 0o755)
	for _, n := range []string{"gone", "gone.tmp", "keep"} {
		os.WriteFile(filepath.Join(h.cursors, n), []byte(ts(t0)), 0o644)
	}
	h.d.ctrs["keep"] = &fakeCtr{labels: shopWeb, tty: true, stopped: true}
	h.d.listed = []string{"keep"}
	h.run(t, func() bool {
		_, e1 := os.Stat(filepath.Join(h.cursors, "gone"))
		_, e2 := os.Stat(filepath.Join(h.cursors, "gone.tmp"))
		return os.IsNotExist(e1) && os.IsNotExist(e2)
	})
	if _, err := os.Stat(filepath.Join(h.cursors, "keep")); err != nil {
		t.Fatal("live container's cursor swept")
	}
}
