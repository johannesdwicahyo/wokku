package logs

import (
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"

	"wokku.cloud/wokkud/internal/control"
)

const (
	MaxBlockAge   = 60 * time.Second
	MaxBlockBytes = 4 << 20 // uncompressed NDJSON
	// MaxBlockSpan caps a block's [start, end] span: a line that would stretch
	// it further closes the block first. Blocks close on wall-clock age, so a
	// fast replay of old sparse lines would otherwise exceed the control
	// plane's 1-day limit (422 -> quarantined).
	MaxBlockSpan = time.Hour
)

// Mirrors AppRecord name validation (plus a length cap); app comes from untrusted labels.
var safeApp = regexp.MustCompile(`^[a-z][a-z0-9-]{0,62}$`)

type block struct {
	f          *os.File
	gz         *gzip.Writer
	tmp        string
	opened     time.Time
	start, end time.Time
	lines      int
	errors     int
	raw        int
}

// Writer keeps one open gzip block per app.
type Writer struct {
	mu     sync.Mutex
	root   string
	now    func() time.Time
	open   map[string]*block
	closed []control.LogBlockMeta // closed by size, awaiting the next FlushDue/CloseAll
}

func NewWriter(root string, now func() time.Time) *Writer {
	return &Writer{root: root, now: now, open: map[string]*block{}}
}

func (w *Writer) Add(app string, l Line) error {
	if !safeApp.MatchString(app) {
		return fmt.Errorf("logs: unsafe app name %q", app)
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	b := w.open[app]
	if b != nil && b.lines > 0 && maxTime(b.end, l.T).Sub(minTime(b.start, l.T)) > MaxBlockSpan {
		if err := w.closeBlock(app, b); err != nil {
			return err
		}
		b = nil
	}
	if b == nil {
		var err error
		if b, err = w.create(app, l.T); err != nil {
			return err
		}
		w.open[app] = b
	}
	data, err := json.Marshal(l)
	if err != nil {
		return err
	}
	data = append(data, '\n')
	if _, err := b.gz.Write(data); err != nil {
		return err
	}
	// min/max, not first/last: backlog replay can append older lines.
	if b.lines == 0 || l.T.Before(b.start) {
		b.start = l.T
	}
	if b.lines == 0 || l.T.After(b.end) {
		b.end = l.T
	}
	b.lines++
	b.raw += len(data)
	if l.L == "error" || l.L == "fatal" {
		b.errors++
	}
	if b.raw >= MaxBlockBytes {
		return w.closeBlock(app, b)
	}
	return nil
}

func maxTime(a, b time.Time) time.Time {
	if a.After(b) {
		return a
	}
	return b
}

func minTime(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}

func (w *Writer) create(app string, t time.Time) (*block, error) {
	dir := filepath.Join(w.root, app, t.UTC().Format("2006-01-02"))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	f, err := os.CreateTemp(dir, "block-*.tmp")
	if err != nil {
		return nil, err
	}
	return &block{f: f, gz: gzip.NewWriter(f), tmp: f.Name(), opened: w.now()}, nil
}

// closeBlock finalizes b, queues its meta, and removes it from open. Caller holds mu.
func (w *Writer) closeBlock(app string, b *block) error {
	delete(w.open, app)
	err := b.gz.Close()
	if cerr := b.f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(b.tmp)
		return err
	}
	raw, err := os.ReadFile(b.tmp)
	if err != nil {
		return err
	}
	sum := sha256.Sum256(raw)
	// Invariant: a .ndjson.gz is only ever visible with a complete .json beside it.
	// The sidecar is written (tmp + rename) first; the data file then appears via
	// os.Link, which also refuses to overwrite. Name collisions bump the end ms.
	// An orphan .json (crash between the two steps) is harmless: the uploader keys on .ndjson.gz.
	// Date dir follows the (min) start, which may differ from the dir the tmp was created in.
	dir := filepath.Join(w.root, app, b.start.UTC().Format("2006-01-02"))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	endMs := b.end.UnixMilli()
	var base string
	for {
		base = filepath.Join(dir, fmt.Sprintf("%d-%d", b.start.UnixMilli(), endMs))
		_, e1 := os.Stat(base + ".ndjson.gz")
		_, e2 := os.Stat(base + ".json")
		if os.IsNotExist(e1) && os.IsNotExist(e2) {
			break
		}
		endMs++
	}
	final := base + ".ndjson.gz"
	m := control.LogBlockMeta{App: app, Start: b.start, End: b.end, Lines: b.lines, Errors: b.errors,
		Bytes: int64(len(raw)), SHA256: hex.EncodeToString(sum[:]), Path: final}
	side, err := json.Marshal(m)
	if err != nil {
		return err
	}
	if err := os.WriteFile(base+".json.tmp", side, 0o644); err != nil {
		return err
	}
	if err := os.Rename(base+".json.tmp", base+".json"); err != nil {
		return err
	}
	if err := os.Link(b.tmp, final); err != nil {
		os.Remove(base + ".json")
		return err
	}
	os.Remove(b.tmp)
	w.closed = append(w.closed, m)
	return nil
}

// FlushDue closes blocks open for MaxBlockAge and returns them plus any closed by size.
func (w *Writer) FlushDue() ([]control.LogBlockMeta, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	var first error
	for app, b := range w.open {
		if w.now().Sub(b.opened) >= MaxBlockAge {
			if err := w.closeBlock(app, b); err != nil && first == nil {
				first = err
			}
		} else if err := b.gz.Flush(); err != nil && first == nil {
			// Sync flush so a hard crash leaves these lines salvageable on disk.
			first = err
		}
	}
	return w.drain(), first
}

// CloseAll closes every open block (shutdown).
func (w *Writer) CloseAll() ([]control.LogBlockMeta, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	var first error
	for app, b := range w.open {
		if err := w.closeBlock(app, b); err != nil && first == nil {
			first = err
		}
	}
	return w.drain(), first
}

func (w *Writer) drain() []control.LogBlockMeta {
	out := w.closed
	w.closed = nil
	return out
}

// Salvage recovers block-*.tmp files a crash left under root/<app>/<date>/:
// the readable lines are re-added as a normal block, then the tmp is deleted.
// Call it before anything else writes. Unreadable tmps are logged and deleted.
func (w *Writer) Salvage() (recovered int, err error) {
	var tmps []string
	filepath.WalkDir(w.root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != w.root && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			return nil
		}
		rel, _ := filepath.Rel(w.root, p)
		if n := d.Name(); strings.HasPrefix(n, "block-") && strings.HasSuffix(n, ".tmp") &&
			strings.Count(rel, string(filepath.Separator)) == 2 {
			tmps = append(tmps, p)
		}
		return nil
	})
	for _, p := range tmps {
		rel, _ := filepath.Rel(w.root, p)
		app := strings.Split(rel, string(filepath.Separator))[0]
		// A crash between closeBlock's os.Link and os.Remove leaves the tmp
		// hardlinked to its finished block: it is already saved, so just drop it.
		if fi, e := os.Stat(p); e == nil {
			if st, ok := fi.Sys().(*syscall.Stat_t); ok && uint64(st.Nlink) > 1 {
				os.Remove(p)
				continue
			}
		}
		lines, rerr := readTruncated(p)
		if rerr != nil {
			log.Printf("logs: salvage %s: unreadable, deleting: %v", p, rerr)
			os.Remove(p)
			continue
		}
		var aerr error
		for _, l := range lines {
			if aerr = w.Add(app, l); aerr != nil {
				break
			}
		}
		if aerr != nil {
			w.discardAll() // the kept tmp is retried whole next start; a partial copy would duplicate
		} else if _, cerr := w.CloseAll(); cerr != nil {
			aerr = cerr
		}
		if aerr != nil {
			// Keep the tmp: a disk error now shouldn't lose it; the next start retries.
			if err == nil {
				err = fmt.Errorf("logs: salvage %s: %w", p, aerr)
			}
			continue
		}
		os.Remove(p)
		recovered += len(lines)
	}
	return recovered, err
}

// discardAll throws away every open block and every block closed since the
// last drain, files included. Salvage only: nothing else has written yet.
func (w *Writer) discardAll() {
	w.mu.Lock()
	defer w.mu.Unlock()
	for app, b := range w.open {
		b.gz.Close()
		b.f.Close()
		os.Remove(b.tmp)
		delete(w.open, app)
	}
	for _, m := range w.drain() {
		os.Remove(m.Path)
		os.Remove(strings.TrimSuffix(m.Path, ".ndjson.gz") + ".json")
	}
}

// readTruncated decodes NDJSON lines from a possibly unfinished gzip file,
// stopping quietly at the first truncation or decode error.
func readTruncated(p string) ([]Line, error) {
	f, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	zr, err := gzip.NewReader(f)
	if err != nil {
		return nil, err
	}
	var out []Line
	dec := json.NewDecoder(zr)
	for {
		var l Line
		if dec.Decode(&l) != nil {
			return out, nil
		}
		out = append(out, l)
	}
}
