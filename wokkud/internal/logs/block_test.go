package logs

import (
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"wokku.cloud/wokkud/internal/control"
)

var t0 = time.Date(2026, 12, 12, 10, 0, 0, 0, time.UTC)

func ln(t time.Time, level, m string) Line {
	return Line{T: t, P: "web", C: "c1", S: "stdout", L: level, M: m}
}

func glob(t *testing.T, root, pat string) []string {
	t.Helper()
	m, _ := filepath.Glob(filepath.Join(root, pat))
	return m
}

func TestWriterRollsAt60s(t *testing.T) {
	root := t.TempDir()
	now := t0
	w := NewWriter(root, func() time.Time { return now })
	w.Add("app", ln(t0, "", "a"))
	w.Add("app", ln(t0.Add(30*time.Second), "", "b"))
	if m, _ := w.FlushDue(); len(m) != 0 {
		t.Fatal("closed too early")
	}
	now = t0.Add(61 * time.Second)
	ms, err := w.FlushDue()
	if err != nil || len(ms) != 1 {
		t.Fatalf("metas=%v err=%v", ms, err)
	}
	m := ms[0]
	if m.Lines != 2 || !m.Start.Equal(t0) || !m.End.Equal(t0.Add(30*time.Second)) {
		t.Fatalf("meta %+v", m)
	}
	want := filepath.Join(root, "app", "2026-12-12", fmt.Sprintf("%d-%d.ndjson.gz", t0.UnixMilli(), t0.Add(30*time.Second).UnixMilli()))
	if m.Path != want {
		t.Fatalf("path %s want %s", m.Path, want)
	}
	if _, err := os.Stat(strings.TrimSuffix(want, ".ndjson.gz") + ".json"); err != nil {
		t.Fatal("no sidecar")
	}
	f, _ := os.Open(want)
	zr, err := gzip.NewReader(f)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(zr)
	if n := strings.Count(string(b), "\n"); n != 2 {
		t.Fatalf("%d lines", n)
	}
}

func TestWriterRollsAt4MiB(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	msg := strings.Repeat("x", 1000)
	for i := 0; i < 5*1024; i++ {
		if err := w.Add("app", ln(t0.Add(time.Duration(i)*time.Millisecond), "", msg)); err != nil {
			t.Fatal(err)
		}
	}
	ms, _ := w.FlushDue()
	if len(ms) < 1 {
		t.Fatal("no size-closed block")
	}
	if len(glob(t, root, "app/*/*.ndjson.gz")) < 1 {
		t.Fatal("no files")
	}
	for _, m := range ms {
		if m.Lines*1000 > MaxBlockBytes+2000 {
			t.Fatalf("block too big: %d lines", m.Lines)
		}
	}
	rest, _ := w.CloseAll()
	if len(ms)+len(rest) < 2 {
		t.Fatalf("want >=2 blocks, got %d", len(ms)+len(rest))
	}
}

func TestWriterErrorsCount(t *testing.T) {
	w := NewWriter(t.TempDir(), func() time.Time { return t0 })
	w.Add("app", ln(t0, "error", "a"))
	w.Add("app", ln(t0, "fatal", "b"))
	w.Add("app", ln(t0, "info", "c"))
	ms, _ := w.CloseAll()
	if len(ms) != 1 || ms[0].Errors != 2 || ms[0].Lines != 3 {
		t.Fatalf("%+v", ms)
	}
}

func TestWriterAtomic(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	w.Add("app", ln(t0, "", "a"))
	if len(glob(t, root, "app/*/*.ndjson.gz")) != 0 || len(glob(t, root, "app/*/*.tmp")) != 1 {
		t.Fatal("open block should be only a .tmp")
	}
	ms, _ := w.CloseAll()
	if len(glob(t, root, "app/*/*.tmp")) != 0 {
		t.Fatal("tmp left behind")
	}
	raw, _ := os.ReadFile(ms[0].Path)
	sum := sha256.Sum256(raw)
	if ms[0].SHA256 != hex.EncodeToString(sum[:]) || ms[0].Bytes != int64(len(raw)) {
		t.Fatal("sha/bytes mismatch")
	}
}

func TestWriterPerApp(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	w.Add("a", ln(t0, "", "x"))
	w.Add("b", ln(t0, "", "y"))
	ms, _ := w.CloseAll()
	if len(ms) != 2 || ms[0].Path == ms[1].Path {
		t.Fatalf("%+v", ms)
	}
}

func TestWriterNoOverwriteOnCollision(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	var ms []control.LogBlockMeta
	for i := 0; i < 2; i++ {
		w.Add("app", ln(t0, "", fmt.Sprint("m", i)))
		m, err := w.CloseAll()
		if err != nil {
			t.Fatal(err)
		}
		ms = append(ms, m...)
	}
	if len(ms) != 2 || ms[0].Path == ms[1].Path {
		t.Fatalf("collision: %+v", ms)
	}
	for _, m := range ms {
		raw, err := os.ReadFile(m.Path)
		if err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256(raw)
		if hex.EncodeToString(sum[:]) != m.SHA256 {
			t.Fatal("sha mismatch for " + m.Path)
		}
		if _, err := os.Stat(strings.TrimSuffix(m.Path, ".ndjson.gz") + ".json"); err != nil {
			t.Fatal("missing sidecar")
		}
	}
}

func TestWriterSidecarAtomic(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	w.Add("app", ln(t0, "", "a"))
	ms, _ := w.CloseAll()
	side := strings.TrimSuffix(ms[0].Path, ".ndjson.gz") + ".json"
	var got control.LogBlockMeta
	b, _ := os.ReadFile(side)
	if err := json.Unmarshal(b, &got); err != nil || got != ms[0] {
		t.Fatalf("sidecar incomplete: %v %+v", err, got)
	}
	if len(glob(t, root, "app/*/*.tmp")) != 0 {
		t.Fatal("tmp left")
	}
	// Sidecar failure must not leave a data file without its .json.
	w.Add("app", ln(t0.Add(time.Hour), "", "b"))
	dir := filepath.Dir(ms[0].Path)
	fi := fmt.Sprintf("%d-%d", t0.Add(time.Hour).UnixMilli(), t0.Add(time.Hour).UnixMilli())
	os.Mkdir(filepath.Join(dir, fi+".json.tmp"), 0o755) // makes the tmp write fail
	if _, err := w.CloseAll(); err == nil {
		t.Fatal("expected error")
	}
	if len(glob(t, root, "app/*/"+fi+".ndjson.gz")) != 0 {
		t.Fatal("data file visible without sidecar")
	}
}

func TestWriterRejectsUnsafeApp(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(filepath.Join(root, "logs"), func() time.Time { return t0 })
	for _, a := range []string{"../x", "a/b", "", "..", "A", "-a"} {
		if err := w.Add(a, ln(t0, "", "x")); err == nil {
			t.Fatalf("accepted %q", a)
		}
	}
	if es, _ := os.ReadDir(root); len(es) != 0 {
		t.Fatal("created something")
	}
}

func TestWriterConcurrentAdd(t *testing.T) {
	w := NewWriter(t.TempDir(), func() time.Time { return t0 })
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(g int) {
			defer wg.Done()
			for i := 0; i < 200; i++ {
				w.Add(fmt.Sprint("app", g%3), ln(t0.Add(time.Duration(i)), "", "x"))
			}
		}(g)
	}
	wg.Wait()
	ms, err := w.CloseAll()
	n := 0
	for _, m := range ms {
		n += m.Lines
	}
	if err != nil || n != 1600 {
		t.Fatalf("lines=%d err=%v", n, err)
	}
}

// A crash leaves block-*.tmp with an unfinished gzip stream (no trailer, maybe
// a half-written line). Salvage turns what's readable into a normal block.
func TestWriterSalvageTruncatedTmp(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "shop", "2026-12-12")
	os.MkdirAll(dir, 0o755)
	tmp := filepath.Join(dir, "block-123.tmp")
	f, _ := os.Create(tmp)
	gz := gzip.NewWriter(f)
	for i, m := range []string{"one", "two"} {
		b, _ := json.Marshal(ln(t0.Add(time.Duration(i)*time.Second), "", m))
		gz.Write(append(b, '\n'))
	}
	gz.Write([]byte(`{"t":"2026-12-12T10:00:02Z","m":"half`))
	gz.Flush() // sync flush: data on disk, no gzip trailer
	f.Close()
	empty := filepath.Join(dir, "block-456.tmp") // crash before the first write
	os.WriteFile(empty, nil, 0o644)
	os.MkdirAll(filepath.Join(root, ".cursors"), 0o755)
	os.WriteFile(filepath.Join(root, ".cursors", "block-9.tmp"), []byte("x"), 0o644)

	w := NewWriter(root, func() time.Time { return t0 })
	n, err := w.Salvage()
	if err != nil || n != 2 {
		t.Fatalf("Salvage = %d, %v; want 2 lines", n, err)
	}
	if got := glob(t, root, "shop/*/*.tmp"); len(got) != 0 {
		t.Fatalf("tmp files left: %v", got)
	}
	if _, err := os.Stat(filepath.Join(root, ".cursors", "block-9.tmp")); err != nil {
		t.Fatal("dot-dirs must be skipped")
	}
	blocks := glob(t, root, "shop/2026-12-12/*.ndjson.gz")
	if len(blocks) != 1 {
		t.Fatalf("blocks = %v", blocks)
	}
	side, err := os.ReadFile(strings.TrimSuffix(blocks[0], ".ndjson.gz") + ".json")
	if err != nil {
		t.Fatal("no sidecar")
	}
	var m control.LogBlockMeta
	json.Unmarshal(side, &m)
	if m.Lines != 2 || !m.Start.Equal(t0) {
		t.Fatalf("meta %+v", m)
	}
	bf, _ := os.Open(blocks[0])
	zr, err := gzip.NewReader(bf)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := io.ReadAll(zr)
	if err != nil || strings.Count(string(raw), "\n") != 2 || !strings.Contains(string(raw), `"m":"two"`) {
		t.Fatalf("block %q err %v", raw, err)
	}
}

// Crash between closeBlock's Link and Remove: the tmp is a hardlink of a
// finished block and must not become a second copy.
func TestWriterSalvageSkipsFinalizedTmp(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	w.Add("shop", ln(t0, "", "a"))
	ms, _ := w.CloseAll()
	tmp := filepath.Join(filepath.Dir(ms[0].Path), "block-1.tmp")
	if err := os.Link(ms[0].Path, tmp); err != nil {
		t.Fatal(err)
	}
	n, err := NewWriter(root, func() time.Time { return t0 }).Salvage()
	if n != 0 || err != nil {
		t.Fatalf("Salvage = %d, %v; want 0", n, err)
	}
	if b := glob(t, root, "shop/*/*.ndjson.gz"); len(b) != 1 {
		t.Fatalf("blocks = %v", b)
	}
	if _, err := os.Stat(tmp); !os.IsNotExist(err) {
		t.Fatal("hardlinked tmp not removed")
	}
}

// FlushDue sync-flushes still-open blocks, so a crash right after keeps them.
func TestWriterFlushDueMakesOpenBlockSalvageable(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	for _, m := range []string{"a", "b", "c"} {
		w.Add("shop", ln(t0, "", m))
	}
	if ms, err := w.FlushDue(); err != nil || len(ms) != 0 {
		t.Fatalf("FlushDue = %v, %v; block not due yet", ms, err)
	}
	// "crash": abandon w, salvage with a fresh writer
	n, err := NewWriter(root, func() time.Time { return t0 }).Salvage()
	if n != 3 || err != nil {
		t.Fatalf("Salvage = %d, %v; want 3", n, err)
	}
}

// A tmp whose lines can't be re-added is kept, and nothing partial is left behind.
func TestWriterSalvageFailureKeepsTmpOnly(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "Bad_App", "2026-12-12") // fails safeApp
	os.MkdirAll(dir, 0o755)
	tmp := filepath.Join(dir, "block-1.tmp")
	f, _ := os.Create(tmp)
	gz := gzip.NewWriter(f)
	b, _ := json.Marshal(ln(t0, "", "a"))
	gz.Write(append(b, '\n'))
	gz.Close()
	f.Close()
	n, err := NewWriter(root, func() time.Time { return t0 }).Salvage()
	if n != 0 || err == nil {
		t.Fatalf("Salvage = %d, %v; want an error", n, err)
	}
	if _, err := os.Stat(tmp); err != nil {
		t.Fatal("tmp must be kept for a retry")
	}
	if got := glob(t, root, "*/*/*"); len(got) != 1 {
		t.Fatalf("files = %v; want only the kept tmp", got)
	}
}

func TestWriterStartEndAreMinMax(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	for _, d := range []time.Duration{30 * time.Second, 0, 10 * time.Second} {
		w.Add("app", ln(t0.Add(d), "", "x"))
	}
	ms, err := w.CloseAll()
	if err != nil || len(ms) != 1 {
		t.Fatalf("%v %v", ms, err)
	}
	m := ms[0]
	if !m.Start.Equal(t0) || !m.End.Equal(t0.Add(30*time.Second)) {
		t.Fatalf("%+v", m)
	}
	want := fmt.Sprintf("%d-%d.ndjson.gz", t0.UnixMilli(), t0.Add(30*time.Second).UnixMilli())
	if filepath.Base(m.Path) != want {
		t.Fatalf("name %s want %s", m.Path, want)
	}
}

// A host back after >1 day: the stopped container's old tail and fresh startup
// lines must not share a block (Rails rejects blocks spanning more than a day).
func TestWriterSplitsOnTimeGap(t *testing.T) {
	root := t.TempDir()
	now := t0
	w := NewWriter(root, func() time.Time { return now })
	old := t0.Add(-48 * time.Hour)
	w.Add("app", ln(old, "", "old tail"))
	w.Add("app", ln(old.Add(time.Second), "", "old tail 2"))
	w.Add("app", ln(t0, "", "startup"))                     // >1h after end: new block
	w.Add("app", ln(t0.Add(-30*time.Minute), "", "replay")) // within 1h: same block
	now = t0.Add(61 * time.Second)
	ms, err := w.FlushDue()
	if err != nil || len(ms) != 2 {
		t.Fatalf("metas=%v err=%v", ms, err)
	}
	for _, m := range ms {
		if m.End.Sub(m.Start) > time.Hour {
			t.Fatalf("block spans %v: %+v", m.End.Sub(m.Start), m)
		}
	}
	// Older line far before start also splits.
	w.Add("app", ln(t0, "", "a"))
	w.Add("app", ln(t0.Add(-3*time.Hour), "", "b"))
	if ms, _ := w.CloseAll(); len(ms) != 2 {
		t.Fatalf("before-start gap not split: %d blocks", len(ms))
	}
}

// A fast replay of sparse lines (30 min apart over 25 h) inside one wall-clock
// window must not build one block spanning more than an hour.
func TestWriterCapsBlockSpan(t *testing.T) {
	root := t.TempDir()
	w := NewWriter(root, func() time.Time { return t0 })
	start := t0.Add(-25 * time.Hour)
	n := 0
	for ts := start; !ts.After(t0); ts = ts.Add(30 * time.Minute) {
		if err := w.Add("app", ln(ts, "", fmt.Sprint(n))); err != nil {
			t.Fatal(err)
		}
		n++
	}
	ms, err := w.CloseAll()
	if err != nil || len(ms) < 2 {
		t.Fatalf("metas=%d err=%v", len(ms), err)
	}
	total := 0
	for _, m := range ms {
		if m.End.Sub(m.Start) > MaxBlockSpan {
			t.Fatalf("block spans %v", m.End.Sub(m.Start))
		}
		total += m.Lines
	}
	if total != n {
		t.Fatalf("lines %d want %d", total, n)
	}
}
