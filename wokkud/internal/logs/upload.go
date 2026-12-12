package logs

import (
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"wokku.cloud/wokkud/internal/control"
)

const (
	blockSuffix = ".ndjson.gz"
	orphanAge   = time.Hour
)

// BlockUploader is satisfied by *control.Client.
type BlockUploader interface {
	UploadLogBlock(control.LogBlockMeta, io.Reader) (int, error)
}

// PruneResult reports what Prune removed and the disk usage afterwards.
type PruneResult struct {
	Deleted           int
	DeletedUnuploaded int
	DiskBytes         int64
}

type diskBlock struct {
	app, data string
	startMS   int64
	uploaded  bool
	end       time.Time // meta.End, or file mtime when the sidecar is unreadable
}

func (b diskBlock) sidecar() string { return strings.TrimSuffix(b.data, blockSuffix) + ".json" }

// scan lists blocks oldest-first (start ms, then filename), skipping dot-dirs,
// *.tmp files and anything that is not a data block.
func scan(root string) []diskBlock {
	var out []diskBlock
	filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != root && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			return nil
		}
		name := d.Name()
		if !strings.HasSuffix(name, blockSuffix) {
			return nil
		}
		rel, _ := filepath.Rel(root, p)
		parts := strings.Split(rel, string(filepath.Separator))
		if len(parts) != 3 {
			return nil
		}
		startStr, _, _ := strings.Cut(name, "-")
		start, e := strconv.ParseInt(startStr, 10, 64)
		if e != nil {
			return nil
		}
		b := diskBlock{app: parts[0], data: p, startMS: start}
		b.uploaded = exists(p + ".ok")
		if raw, e := os.ReadFile(b.sidecar()); e == nil {
			var m control.LogBlockMeta
			if json.Unmarshal(raw, &m) == nil {
				b.end = m.End
			}
		}
		if b.end.IsZero() {
			if fi, e := d.Info(); e == nil {
				b.end = fi.ModTime()
			}
		}
		out = append(out, b)
		return nil
	})
	sort.Slice(out, func(i, j int) bool {
		if out[i].startMS != out[j].startMS {
			return out[i].startMS < out[j].startMS
		}
		return out[i].data < out[j].data
	})
	return out
}

func exists(p string) bool { _, err := os.Stat(p); return err == nil }

// quarantine moves a poison block (and its sidecar) out of the upload queue but
// keeps it for a human; Prune expires it by age/cap.
func quarantine(b diskBlock, reason string) {
	log.Printf("logs: quarantining %s: %s", b.data, reason)
	os.Rename(b.data, b.data+".bad")
	if exists(b.sidecar()) {
		os.Rename(b.sidecar(), b.sidecar()+".bad")
	}
}

// UploadPending uploads up to max un-uploaded blocks oldest-first, stopping at
// the first error. Any nil error from the uploader counts as success.
func UploadPending(root string, up BlockUploader, max int) (int, error) {
	uploaded := 0
	for _, b := range scan(root) {
		if uploaded >= max {
			break
		}
		if b.uploaded {
			continue
		}
		var meta control.LogBlockMeta
		raw, err := os.ReadFile(b.sidecar())
		if err == nil {
			err = json.Unmarshal(raw, &meta)
		}
		if err == nil && (meta.App == "" || meta.End.IsZero()) {
			err = fmt.Errorf("incomplete sidecar")
		}
		if err != nil {
			quarantine(b, "bad sidecar: "+err.Error())
			continue
		}
		f, err := os.Open(b.data)
		if err != nil {
			return uploaded, err
		}
		status, err := up.UploadLogBlock(meta, f)
		f.Close()
		if err != nil {
			// Only a malformed/oversized/invalid block is a permanent rejection;
			// everything else (401/403/404 token rotation, blocklist, missing
			// route, 408/429, 5xx, network) is retryable: keep the block queued.
			if status == 400 || status == 413 || status == 422 {
				quarantine(b, fmt.Sprintf("rejected (%d): %v", status, err))
				continue
			}
			return uploaded, err
		}
		if err := os.WriteFile(b.data+".ok", nil, 0o644); err != nil {
			return uploaded, err
		}
		uploaded++
	}
	return uploaded, nil
}

func dirSize(root string) (n int64) {
	filepath.WalkDir(root, func(_ string, d fs.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			if fi, e := d.Info(); e == nil {
				n += fi.Size()
			}
		}
		return nil
	})
	return n
}

// Prune deletes uploaded blocks past retention, then (only while over capBytes)
// oldest uploaded blocks, then oldest un-uploaded ones. Un-uploaded blocks are
// never deleted for age alone.
func Prune(root string, retentionDays map[string]int, defaultDays int, capBytes int64, now time.Time) PruneResult {
	var res PruneResult
	blocks := scan(root)

	remove := func(b diskBlock) (freed int64) {
		for _, p := range []string{b.data, b.sidecar(), b.data + ".ok"} {
			if fi, err := os.Stat(p); err == nil && os.Remove(p) == nil {
				freed += fi.Size()
			}
		}
		res.Deleted++
		if !b.uploaded {
			res.DeletedUnuploaded++
		}
		return freed
	}

	var bad []diskBlock
	filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != root && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			return nil
		}
		rel, _ := filepath.Rel(root, p)
		if strings.HasSuffix(p, blockSuffix+".bad") && len(strings.Split(rel, string(filepath.Separator))) == 3 {
			fi, e := d.Info()
			if e != nil {
				return nil
			}
			startStr, _, _ := strings.Cut(d.Name(), "-")
			start, _ := strconv.ParseInt(startStr, 10, 64)
			bad = append(bad, diskBlock{app: strings.Split(rel, string(filepath.Separator))[0], data: strings.TrimSuffix(p, ".bad"), startMS: start, end: fi.ModTime()})
		}
		return nil
	})
	sort.Slice(bad, func(i, j int) bool { return bad[i].startMS < bad[j].startMS })
	removeBad := func(b diskBlock) (freed int64) {
		for _, p := range []string{b.data + ".bad", b.sidecar() + ".bad"} {
			if fi, err := os.Stat(p); err == nil && os.Remove(p) == nil {
				freed += fi.Size()
			}
		}
		res.Deleted++
		return freed
	}

	var rest []diskBlock
	var keptBad []diskBlock
	for _, b := range bad {
		days, ok := retentionDays[b.app]
		if !ok {
			days = defaultDays
		}
		if now.Sub(b.end) > time.Duration(days)*24*time.Hour {
			removeBad(b)
		} else {
			keptBad = append(keptBad, b)
		}
	}
	for _, b := range blocks {
		days, ok := retentionDays[b.app]
		if !ok {
			days = defaultDays
		}
		if b.uploaded && now.Sub(b.end) > time.Duration(days)*24*time.Hour {
			remove(b)
		} else {
			rest = append(rest, b)
		}
	}

	// Orphan sidecars / temp sidecars (crash leftovers); block-*.tmp is left to salvage.
	filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != root && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			return nil
		}
		n := d.Name()
		orphan := strings.HasSuffix(n, ".json.tmp") ||
			(strings.HasSuffix(n, ".json") && !exists(strings.TrimSuffix(p, ".json")+blockSuffix))
		if fi, e := d.Info(); orphan && e == nil && now.Sub(fi.ModTime()) > orphanAge {
			os.Remove(p)
		}
		return nil
	})

	if size := dirSize(root); size > capBytes {
		// uploaded first, then quarantined, then un-uploaded
		for _, b := range rest {
			if size <= capBytes {
				break
			}
			if b.uploaded {
				size -= remove(b)
			}
		}
		for _, b := range keptBad {
			if size <= capBytes {
				break
			}
			size -= removeBad(b)
		}
		for _, b := range rest {
			if size <= capBytes {
				break
			}
			if !b.uploaded {
				size -= remove(b)
			}
		}
	}

	// Drop emptied app/date dirs, deepest first (os.Remove fails on non-empty).
	var dirs []string
	filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err == nil && d.IsDir() {
			if p != root && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			if p != root {
				dirs = append(dirs, p)
			}
		}
		return nil
	})
	for i := len(dirs) - 1; i >= 0; i-- {
		// Fresh dirs may be mid-write (writer MkdirAll -> CreateTemp); leave them.
		if fi, err := os.Stat(dirs[i]); err == nil && now.Sub(fi.ModTime()) > orphanAge {
			os.Remove(dirs[i])
		}
	}

	res.DiskBytes = dirSize(root)
	return res
}
