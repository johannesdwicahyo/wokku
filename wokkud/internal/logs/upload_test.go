package logs

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"wokku.cloud/wokkud/internal/control"
)

var testNow = time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)

// mkBlock writes a block + sidecar under root and returns the data path.
func mkBlock(t *testing.T, root, app string, end time.Time, size int, uploaded bool) string {
	t.Helper()
	start := end.Add(-time.Minute)
	dir := filepath.Join(root, app, start.UTC().Format("2006-01-02"))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	base := fmt.Sprintf("%d-%d", start.UnixMilli(), end.UnixMilli())
	data := filepath.Join(dir, base+".ndjson.gz")
	if err := os.WriteFile(data, make([]byte, size), 0o644); err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(control.LogBlockMeta{App: app, Start: start, End: end, Lines: 1})
	if err := os.WriteFile(filepath.Join(dir, base+".json"), b, 0o644); err != nil {
		t.Fatal(err)
	}
	if uploaded {
		if err := os.WriteFile(data+".ok", nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return data
}

type fakeUp struct {
	calls  []control.LogBlockMeta
	failOn int // 1-based call number that fails; 0 = never
}

func (f *fakeUp) UploadLogBlock(m control.LogBlockMeta, r io.Reader) (int, error) {
	f.calls = append(f.calls, m)
	if len(f.calls) == f.failOn {
		return 0, errors.New("boom")
	}
	return 201, nil
}

func TestUploadOrderAndStop(t *testing.T) {
	root := t.TempDir()
	p3 := mkBlock(t, root, "a", testNow.Add(-1*time.Hour), 10, false)
	p1 := mkBlock(t, root, "b", testNow.Add(-3*time.Hour), 10, false)
	p2 := mkBlock(t, root, "a", testNow.Add(-2*time.Hour), 10, false)

	f := &fakeUp{failOn: 2}
	n, err := UploadPending(root, f, 10)
	if err == nil || n != 1 {
		t.Fatalf("n=%d err=%v", n, err)
	}
	if !exists(p1+".ok") || exists(p2+".ok") || exists(p3+".ok") {
		t.Fatal("only oldest should be marked")
	}
	f2 := &fakeUp{}
	n, err = UploadPending(root, f2, 10)
	if err != nil || n != 2 {
		t.Fatalf("n=%d err=%v", n, err)
	}
	if !f2.calls[0].End.Equal(testNow.Add(-2*time.Hour)) || !f2.calls[1].End.Equal(testNow.Add(-time.Hour)) {
		t.Fatalf("order: %+v", f2.calls)
	}
	if !exists(p2+".ok") || !exists(p3+".ok") {
		t.Fatal("missing .ok")
	}
}

func TestUploadMaxAndSkips(t *testing.T) {
	root := t.TempDir()
	mkBlock(t, root, "a", testNow.Add(-3*time.Hour), 10, true)
	mkBlock(t, root, "a", testNow.Add(-2*time.Hour), 10, false)
	mkBlock(t, root, "a", testNow.Add(-1*time.Hour), 10, false)
	os.MkdirAll(filepath.Join(root, ".cursors"), 0o755)
	os.WriteFile(filepath.Join(root, ".cursors", "x.ndjson.gz"), nil, 0o644)
	os.WriteFile(filepath.Join(root, "a", "block-1.tmp"), nil, 0o644)
	os.WriteFile(filepath.Join(root, "a", "orphan.json"), []byte("{}"), 0o644)

	f := &fakeUp{}
	n, err := UploadPending(root, f, 1)
	if err != nil || n != 1 || len(f.calls) != 1 || !f.calls[0].End.Equal(testNow.Add(-2*time.Hour)) {
		t.Fatalf("n=%d err=%v calls=%v", n, err, f.calls)
	}
}

func TestPruneRetention(t *testing.T) {
	root := t.TempDir()
	old := mkBlock(t, root, "a", testNow.Add(-3*24*time.Hour), 10, true)
	fresh := mkBlock(t, root, "a", testNow.Add(-time.Hour), 10, true)
	other := mkBlock(t, root, "b", testNow.Add(-3*24*time.Hour), 10, true) // default 7d

	r := Prune(root, map[string]int{"a": 2}, 7, 1<<30, testNow)
	if r.Deleted != 1 || r.DeletedUnuploaded != 0 {
		t.Fatalf("%+v", r)
	}
	if exists(old) || exists(old+".ok") || exists(old[:len(old)-len(".ndjson.gz")]+".json") {
		t.Fatal("old not fully removed")
	}
	if !exists(fresh) || !exists(other) {
		t.Fatal("kept blocks removed")
	}
	if r.DiskBytes <= 0 {
		t.Fatal("disk bytes")
	}
}

func TestPruneKeepsUnuploadedUnderCap(t *testing.T) {
	root := t.TempDir()
	p := mkBlock(t, root, "a", testNow.Add(-30*24*time.Hour), 10, false)
	r := Prune(root, nil, 7, 1<<30, testNow)
	if r.Deleted != 0 || !exists(p) {
		t.Fatalf("%+v", r)
	}
}

func TestPruneCapDeletesOldestFirst(t *testing.T) {
	root := t.TempDir()
	u1 := mkBlock(t, root, "a", testNow.Add(-5*time.Hour), 1000, true)
	n1 := mkBlock(t, root, "a", testNow.Add(-4*time.Hour), 1000, false)
	u2 := mkBlock(t, root, "a", testNow.Add(-3*time.Hour), 1000, true)
	n2 := mkBlock(t, root, "a", testNow.Add(-2*time.Hour), 1000, false)

	// cap fits two data files + small sidecars: uploaded ones go first.
	r := Prune(root, nil, 7, 2400, testNow)
	if exists(u1) || exists(u2) || !exists(n1) || !exists(n2) || r.Deleted != 2 || r.DeletedUnuploaded != 0 {
		t.Fatalf("%+v", r)
	}
	// now cap forces un-uploaded deletion, oldest first.
	r = Prune(root, nil, 7, 1200, testNow)
	if exists(n1) || !exists(n2) || r.Deleted != 1 || r.DeletedUnuploaded != 1 {
		t.Fatalf("%+v", r)
	}
}

func TestPruneRemovesEmptyDirsAndOrphans(t *testing.T) {
	root := t.TempDir()
	mkBlock(t, root, "a", testNow.Add(-30*24*time.Hour), 10, true)
	os.MkdirAll(filepath.Join(root, ".cursors"), 0o755)
	dir := filepath.Join(root, "b", "2026-12-12")
	os.MkdirAll(dir, 0o755)
	oldOrphan := filepath.Join(dir, "1-2.json")
	newOrphan := filepath.Join(dir, "3-4.json")
	tmp := filepath.Join(dir, "block-9.tmp")
	for _, p := range []string{oldOrphan, newOrphan, tmp} {
		os.WriteFile(p, []byte("{}"), 0o644)
	}
	pruneNow := time.Now().Add(90 * time.Minute)
	past := time.Now().Add(-2 * time.Hour)
	os.Chtimes(oldOrphan, past, past)
	os.Chtimes(tmp, past, past)
	os.Chtimes(newOrphan, pruneNow.Add(-45*time.Minute), pruneNow.Add(-45*time.Minute))

	Prune(root, nil, 7, 1<<30, pruneNow)
	if exists(filepath.Join(root, "a")) {
		t.Fatal("empty app dir remains")
	}
	if !exists(filepath.Join(root, ".cursors")) || !exists(root) {
		t.Fatal("root/.cursors must stay")
	}
	if exists(oldOrphan) || !exists(newOrphan) || !exists(tmp) {
		t.Fatal("orphan handling wrong")
	}
}

func TestUploadSkipsCorruptSidecar(t *testing.T) {
	root := t.TempDir()
	bad := mkBlock(t, root, "a", testNow.Add(-3*time.Hour), 10, false)
	good := mkBlock(t, root, "a", testNow.Add(-2*time.Hour), 10, false)
	side := bad[:len(bad)-len(".ndjson.gz")] + ".json"
	os.WriteFile(side, []byte(`{"app":`), 0o644)

	f := &fakeUp{}
	n, err := UploadPending(root, f, 10)
	if err != nil || n != 1 || !exists(good+".ok") {
		t.Fatalf("n=%d err=%v", n, err)
	}
	if exists(bad) || !exists(bad+".bad") || !exists(side+".bad") {
		t.Fatal("bad block not quarantined")
	}
}

type statusUp struct {
	status int
	calls  int
}

func (s *statusUp) UploadLogBlock(control.LogBlockMeta, io.Reader) (int, error) {
	s.calls++
	if s.calls == 1 {
		return s.status, errors.New("rejected")
	}
	return 201, nil
}

func TestUploadSkipsPermanentReject(t *testing.T) {
	root := t.TempDir()
	first := mkBlock(t, root, "a", testNow.Add(-3*time.Hour), 10, false)
	second := mkBlock(t, root, "a", testNow.Add(-2*time.Hour), 10, false)
	n, err := UploadPending(root, &statusUp{status: 422}, 10)
	if err != nil || n != 1 || !exists(first+".bad") || !exists(second+".ok") {
		t.Fatalf("n=%d err=%v", n, err)
	}
	for _, st := range []int{400, 413} {
		root := t.TempDir()
		blk := mkBlock(t, root, "a", testNow.Add(-3*time.Hour), 10, false)
		if _, err := UploadPending(root, &statusUp{status: st}, 10); err != nil || !exists(blk+".bad") {
			t.Fatalf("status %d not quarantined: err=%v", st, err)
		}
	}

	// Auth/route/blocklist failures (401/403/404) are transient from the host's view.
	for _, st := range []int{503, 429, 408, 0, 401, 403, 404, 409} {
		root := t.TempDir()
		blk := mkBlock(t, root, "a", testNow.Add(-3*time.Hour), 10, false)
		n, err := UploadPending(root, &statusUp{status: st}, 10)
		if err == nil || n != 0 || exists(blk+".bad") || !exists(blk) {
			t.Fatalf("status %d: n=%d err=%v", st, n, err)
		}
	}
}

func TestPruneKeepsFreshEmptyDir(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "a", "2026-12-12")
	os.MkdirAll(dir, 0o755)
	Prune(root, nil, 7, 1<<30, time.Now())
	if !exists(dir) {
		t.Fatal("fresh empty dir removed")
	}
}

func TestPruneDeletesBadByAgeAndCap(t *testing.T) {
	root := t.TempDir()
	old := mkBlock(t, root, "a", testNow.Add(-30*24*time.Hour), 10, false)
	quarantine(diskBlock{data: old}, "test")
	os.Chtimes(old+".bad", testNow.Add(-30*24*time.Hour), testNow.Add(-30*24*time.Hour))
	r := Prune(root, nil, 7, 1<<30, testNow)
	if exists(old+".bad") || r.Deleted != 1 || r.DeletedUnuploaded != 0 {
		t.Fatalf("%+v", r)
	}

	// cap: bad goes after uploaded, before un-uploaded
	b := mkBlock(t, root, "a", testNow.Add(-4*time.Hour), 1000, false)
	quarantine(diskBlock{data: b}, "test")
	un := mkBlock(t, root, "a", testNow.Add(-3*time.Hour), 1000, false)
	r = Prune(root, nil, 7, 1500, testNow)
	if exists(b+".bad") || !exists(un) || r.DiskBytes < 1000 {
		t.Fatalf("%+v", r)
	}
}
