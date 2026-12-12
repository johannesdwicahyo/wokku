package logs

import (
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sync"
	"time"

	"wokku.cloud/wokkud/internal/control"
)

const (
	MaxBlockAge   = 60 * time.Second
	MaxBlockBytes = 4 << 20 // uncompressed NDJSON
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
	if b.lines == 0 {
		b.start = l.T
	}
	b.end = l.T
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
	dir := filepath.Dir(b.tmp)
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
