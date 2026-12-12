package logs

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/containerd/errdefs"
	"github.com/docker/docker/api/types/container"
	"github.com/docker/docker/api/types/events"
	"github.com/docker/docker/api/types/filters"
	"github.com/docker/docker/pkg/stdcopy"
)

// DockerAPI is the subset of *client.Client the collector uses.
type DockerAPI interface {
	ContainerList(ctx context.Context, options container.ListOptions) ([]container.Summary, error)
	ContainerInspect(ctx context.Context, containerID string) (container.InspectResponse, error)
	ContainerLogs(ctx context.Context, containerID string, options container.LogsOptions) (io.ReadCloser, error)
	Events(ctx context.Context, options events.ListOptions) (<-chan events.Message, <-chan error)
}

// Sink receives every line that passed the rate limiter (drains). Send must not block.
type Sink interface {
	Send(app string, l Line)
}

const (
	maxReadLine    = 64 << 10 // per-line read buffer; the rest of a longer line is discarded
	cursorEvery    = time.Second
	warnEvery      = time.Minute
	eventsBackoff  = 5 * time.Second
	retryMin       = time.Second // failed follows retry with backoff doubling to retryMax
	retryMax       = 30 * time.Second
	labelWokkuApp  = "wokku.app"
	labelWokkuProc = "wokku.process"
	labelWokkuRun  = "wokku.run"
)

// Collector follows labelled app containers and feeds their lines to the
// limiter, the block writer and the sink, with a resume cursor per container.
type Collector struct {
	api       DockerAPI
	w         *Writer
	lim       *Limiter
	sink      Sink
	cursorDir string
	now       func() time.Time
	backoff   time.Duration
	retryMin  time.Duration
	started   time.Time // Run start; containers without a cursor are read from max(StartedAt, started)

	mu        sync.Mutex
	following map[string]*follower // container id -> active follower
	apps      map[string]bool      // apps seen, for DropMarkers
	warned    map[string]time.Time
	wg        sync.WaitGroup
}

type follower struct {
	restart   bool // a start event arrived while still draining: follow again on exit
	destroyed bool // destroy event arrived: drop the cursor on exit
}

func NewCollector(api DockerAPI, w *Writer, lim *Limiter, sink Sink, cursorDir string) *Collector {
	return &Collector{api: api, w: w, lim: lim, sink: sink, cursorDir: cursorDir, now: time.Now,
		backoff: eventsBackoff, retryMin: retryMin, following: map[string]*follower{}, apps: map[string]bool{}, warned: map[string]time.Time{}}
}

// Run follows running containers and reacts to container events until ctx is
// done, then waits for every follower to write its final cursor.
func (c *Collector) Run(ctx context.Context) error {
	defer c.wg.Wait()
	c.started = c.now()
	if err := os.MkdirAll(c.cursorDir, 0o755); err != nil {
		return err
	}
	f := filters.NewArgs()
	f.Add("type", "container")
	f.Add("label", labelWokkuApp)
	for _, e := range []string{"start", "destroy"} {
		f.Add("event", e)
	}
	for ctx.Err() == nil {
		// Subscribe before listing so a start between the two isn't missed.
		evCtx, cancel := context.WithCancel(ctx)
		msgs, errs := c.api.Events(evCtx, events.ListOptions{Filters: f})
		if list, err := c.api.ContainerList(ctx, container.ListOptions{All: true}); err != nil {
			c.warn("list", "logs: container list: %v", err)
		} else {
			live := map[string]bool{}
			for _, s := range list {
				live[s.ID] = true
				if s.State == container.StateRunning {
					c.start(ctx, s.ID, true)
				} else if _, err := os.Stat(filepath.Join(c.cursorDir, s.ID)); err == nil {
					c.start(ctx, s.ID, false) // stopped while we were down: drain its tail once
				}
			}
			c.sweep(live)
		}
		err := c.consume(ctx, msgs, errs)
		cancel()
		if ctx.Err() != nil {
			break
		}
		c.warn("events", "logs: docker events: %v; re-listing in %s", err, c.backoff)
		select {
		case <-time.After(c.backoff):
		case <-ctx.Done():
		}
	}
	return nil
}

func (c *Collector) consume(ctx context.Context, msgs <-chan events.Message, errs <-chan error) error {
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err, ok := <-errs:
			if !ok {
				err = errors.New("error stream closed")
			}
			return err
		case m, ok := <-msgs:
			if !ok {
				return errors.New("event stream closed")
			}
			switch m.Action {
			case events.ActionStart:
				c.start(ctx, m.Actor.ID, true)
			case events.ActionDestroy:
				c.destroyed(m.Actor.ID)
			}
		}
	}
}

// sweep removes cursor files (and stray .tmp) of containers Docker no longer has,
// i.e. whose destroy event was missed while the unit was down.
func (c *Collector) sweep(live map[string]bool) {
	entries, err := os.ReadDir(c.cursorDir)
	if err != nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, e := range entries {
		id := strings.TrimSuffix(e.Name(), ".tmp")
		if !live[id] && c.following[id] == nil {
			os.Remove(filepath.Join(c.cursorDir, e.Name()))
		}
	}
}

// start reads id's logs (following them, or a one-shot drain when follow is
// false) unless already doing so; a running reader is told to re-follow when it ends.
func (c *Collector) start(ctx context.Context, id string, follow bool) {
	if strings.ContainsAny(id, `/\`) || id == "" || id[0] == '.' {
		return // ids name cursor files
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if f := c.following[id]; f != nil {
		f.restart = true
		return
	}
	c.following[id] = &follower{}
	c.wg.Add(1)
	go c.run(ctx, id, follow)
}

func (c *Collector) destroyed(id string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if f := c.following[id]; f != nil {
		f.destroyed = true
		return
	}
	os.Remove(filepath.Join(c.cursorDir, id))
}

func (c *Collector) run(ctx context.Context, id string, follow bool) {
	defer c.wg.Done()
	wait := c.retryMin
	for {
		retry := c.readOnce(ctx, id, follow)
		c.mu.Lock()
		f := c.following[id]
		if f.destroyed {
			os.Remove(filepath.Join(c.cursorDir, id))
		}
		if f.destroyed || ctx.Err() != nil || (!retry && !f.restart) {
			delete(c.following, id)
			c.mu.Unlock()
			return
		}
		restart := f.restart
		f.restart = false
		c.mu.Unlock()
		if restart {
			follow, wait = true, c.retryMin
			continue
		}
		// Transient failure: try again until the container is gone (NotFound).
		// A container that stopped meanwhile is simply read to EOF on the next try.
		select {
		case <-time.After(wait):
		case <-ctx.Done():
		}
		wait = min(wait*2, retryMax)
	}
}

// readOnce reads id's logs until EOF (container stopped; immediately when
// follow is false) or ctx is done. It reports whether a transient failure
// cut the read short and it should be retried.
func (c *Collector) readOnce(ctx context.Context, id string, follow bool) (retry bool) {
	insp, err := c.api.ContainerInspect(ctx, id)
	if err != nil || insp.ContainerJSONBase == nil || insp.Config == nil {
		if errdefs.IsNotFound(err) {
			return false
		}
		c.warn("inspect:"+id, "logs: inspect %.12s: %v", id, err)
		return true
	}
	labels := insp.Config.Labels
	app := labels[labelWokkuApp]
	if app == "" {
		return false // not an app container (datastore, infra)
	}
	if !safeApp.MatchString(app) {
		c.warn("label:"+id, "logs: skipping container %.12s: unsafe wokku.app label %q", id, app)
		return false
	}
	proc := labels[labelWokkuProc]
	if proc == "" && labels[labelWokkuRun] == "true" {
		proc = "run"
	}
	c.mu.Lock()
	c.apps[app] = true
	c.mu.Unlock()

	cur := &cursor{path: filepath.Join(c.cursorDir, id)}
	cur.load()
	since := cur.from
	if since.IsZero() {
		// No cursor: never replay history the old pipeline already shipped.
		// Containers already running at Run start are read from then, newer ones from their start.
		cur.floor = c.started
		if insp.State != nil {
			if st, err := time.Parse(time.RFC3339Nano, insp.State.StartedAt); err == nil && st.After(cur.floor) {
				cur.floor = st
			}
		}
		since = cur.floor
	}
	opts := container.LogsOptions{ShowStdout: true, ShowStderr: true, Follow: follow, Timestamps: true,
		Since: strconv.FormatInt(since.Unix(), 10)} // second granularity; finer lines filtered in handle
	rc, err := c.api.ContainerLogs(ctx, id, opts)
	if err != nil {
		c.warn("logs:"+id, "logs: follow %.12s: %v", id, err)
		return !errdefs.IsNotFound(err)
	}
	stop := context.AfterFunc(ctx, func() { rc.Close() })
	defer stop()
	defer rc.Close()
	defer cur.save()

	src := source{c: c, app: app, proc: proc, name: strings.TrimPrefix(insp.Name, "/"), cur: cur}
	if insp.Config.Tty {
		err = src.read(rc, "stdout")
		return err != io.EOF
	}
	outR, outW := io.Pipe()
	errR, errW := io.Pipe()
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); src.read(outR, "stdout"); outR.CloseWithError(io.EOF) }()
	go func() { defer wg.Done(); src.read(errR, "stderr"); errR.CloseWithError(io.EOF) }()
	_, err = stdcopy.StdCopy(outW, errW, rc)
	outW.CloseWithError(err)
	errW.CloseWithError(err)
	wg.Wait()
	return err != nil
}

// cursor is the resume point for one container: from is what was on disk at
// start (lines at or before it are dupes); floor, used when there was no
// cursor, drops lines before it; last is the newest line processed.
type cursor struct {
	path    string
	from    time.Time
	floor   time.Time
	mu      sync.Mutex
	last    time.Time
	written time.Time
}

func (k *cursor) load() {
	b, err := os.ReadFile(k.path)
	if err != nil {
		return
	}
	if t, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(string(b))); err == nil {
		k.from, k.last = t, t
	}
}

// advance records t and persists at most once per cursorEvery.
func (k *cursor) advance(t time.Time) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if t.After(k.last) {
		k.last = t
	}
	if time.Since(k.written) >= cursorEvery {
		k.writeLocked()
	}
}

func (k *cursor) save() {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.writeLocked()
}

func (k *cursor) writeLocked() {
	if k.last.IsZero() {
		return
	}
	k.written = time.Now()
	tmp := k.path + ".tmp"
	if os.WriteFile(tmp, []byte(k.last.UTC().Format(time.RFC3339Nano)), 0o644) == nil {
		os.Rename(tmp, k.path)
	}
}

type source struct {
	c         *Collector
	app, proc string
	name      string
	cur       *cursor
}

// read splits r into lines without ever buffering more than maxReadLine of one line.
// It returns the error that ended the read (io.EOF when clean).
func (s source) read(r io.Reader, stream string) error {
	br := bufio.NewReaderSize(r, maxReadLine)
	for {
		b, err := br.ReadSlice('\n')
		if errors.Is(err, bufio.ErrBufferFull) {
			s.handle(string(b), stream)
			for errors.Is(err, bufio.ErrBufferFull) { // discard the rest of the line
				_, err = br.ReadSlice('\n')
			}
			if err != nil {
				return err
			}
			continue
		}
		if len(b) > 0 {
			s.handle(string(b), stream)
		}
		if err != nil {
			return err
		}
	}
}

func (s source) handle(raw, stream string) {
	t, msg := s.c.now().UTC(), raw
	if i := strings.IndexByte(raw, ' '); i > 0 {
		if pt, err := time.Parse(time.RFC3339Nano, raw[:i]); err == nil {
			t, msg = pt, raw[i+1:]
		}
	}
	if !s.cur.from.IsZero() && !t.After(s.cur.from) {
		return // already collected before the restart
	}
	if t.Before(s.cur.floor) {
		return // history from before this collector or container started
	}
	// ponytail: the cursor also advances past rate-limited lines, so a restart neither replays nor re-counts them.
	s.cur.advance(t)
	if !s.c.lim.Allow(s.app) {
		return
	}
	l := NewLine(t, s.proc, s.name, stream, msg)
	if err := s.c.w.Add(s.app, l); err != nil {
		s.c.warn("add:"+s.app, "logs: write %s: %v", s.app, err)
		return
	}
	s.c.sink.Send(s.app, l)
}

// DropMarkers writes a warn line for every app the limiter dropped lines from.
func (c *Collector) DropMarkers() error {
	c.mu.Lock()
	apps := make([]string, 0, len(c.apps))
	for a := range c.apps {
		apps = append(apps, a)
	}
	c.mu.Unlock()
	var first error
	for _, a := range apps {
		n := c.lim.TakeDropped(a)
		if n == 0 {
			continue
		}
		l := NewLine(c.now(), "", "", "stderr", fmt.Sprintf("[wokku] dropped %d lines (rate limit)", n))
		l.L = "warn"
		if err := c.w.Add(a, l); err != nil && first == nil {
			first = err
		}
	}
	return first
}

// warn logs at most once per warnEvery per key so a broken container can't flood the journal.
func (c *Collector) warn(key, format string, args ...any) {
	c.mu.Lock()
	now := c.now()
	if t, ok := c.warned[key]; ok && now.Sub(t) < warnEvery {
		c.mu.Unlock()
		return
	}
	if len(c.warned) > 1000 { // ponytail: crude bound on keys; fine for a few hundred containers
		c.warned = map[string]time.Time{}
	}
	c.warned[key] = now
	c.mu.Unlock()
	log.Printf(format, args...)
}
