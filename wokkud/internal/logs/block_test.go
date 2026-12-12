package logs

import (
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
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
