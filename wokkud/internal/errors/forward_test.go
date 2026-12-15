package errintake

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"wokku.cloud/wokkud/internal/control"
)

type fakePoster struct {
	status int
	err    error
	bodies [][]byte
}

func (f *fakePoster) PostErrorEvents(gz []byte) (int, error) {
	f.bodies = append(f.bodies, gz)
	return f.status, f.err
}

func TestQueueBounds(t *testing.T) {
	q := NewQueue(1000, 32<<20)
	for i := 0; i < 1000; i++ {
		if !q.Enqueue("a", []byte(`{}`)) {
			t.Fatalf("event %d refused", i)
		}
	}
	if q.Enqueue("a", []byte(`{}`)) {
		t.Fatal("1001st accepted")
	}
	b := NewQueue(1000, 1024)
	ev := []byte(`"` + strings.Repeat("x", 598) + `"`)
	if !b.Enqueue("a", ev) || b.Enqueue("a", ev) {
		t.Fatal("byte bound not enforced")
	}
}

func TestFlushBatchFormat(t *testing.T) {
	q := NewQueue(10, 1<<20)
	at := time.Date(2026, 12, 15, 1, 2, 3, 4, time.FixedZone("x", 3600))
	q.now = func() time.Time { return at }
	for i := 0; i < 5; i++ {
		q.Enqueue("app-1", []byte(`{"n":1}`))
	}
	p := &fakePoster{status: 202}
	sent, err := q.Flush(p, 3, time.Now())
	if err != nil || sent != 3 || q.Len() != 2 {
		t.Fatalf("sent=%d err=%v len=%d", sent, err, q.Len())
	}
	zr, err := gzip.NewReader(bytes.NewReader(p.bodies[0]))
	if err != nil {
		t.Fatal(err)
	}
	sc := bufio.NewScanner(zr)
	n := 0
	for sc.Scan() {
		var l struct {
			AppID      string          `json:"app_id"`
			ReceivedAt string          `json:"received_at"`
			Event      json.RawMessage `json:"event"`
		}
		if err := json.Unmarshal(sc.Bytes(), &l); err != nil {
			t.Fatal(err)
		}
		if l.AppID != "app-1" || l.ReceivedAt != "2026-12-15T00:02:03.000000004Z" || string(l.Event) != `{"n":1}` {
			t.Fatalf("bad line %s", sc.Text())
		}
		n++
	}
	if n != 3 {
		t.Fatalf("lines=%d", n)
	}
}

func TestFlushKeepsOnFailure(t *testing.T) {
	q := NewQueue(10, 1<<20)
	q.Enqueue("a", []byte(`1`))
	q.Enqueue("b", []byte(`2`))
	p := &fakePoster{status: 503}
	if _, err := q.Flush(p, 10, time.Now()); err == nil || q.Len() != 2 {
		t.Fatalf("err=%v len=%d", err, q.Len())
	}
	p.status, p.err = 0, errors.New("net")
	if _, err := q.Flush(p, 10, time.Now()); err == nil || q.Len() != 2 {
		t.Fatal("transport error should keep events")
	}
	p.status, p.err = 202, nil
	q.Flush(p, 10, time.Now())
	zr, _ := gzip.NewReader(bytes.NewReader(p.bodies[2]))
	var buf bytes.Buffer
	buf.ReadFrom(zr)
	s := buf.String()
	if strings.Index(s, `"a"`) > strings.Index(s, `"b"`) || q.Len() != 0 {
		t.Fatalf("order/len wrong: %s %d", s, q.Len())
	}
}

func TestFlushDropsOn422(t *testing.T) {
	for _, code := range []int{400, 413, 422} {
		q := NewQueue(10, 1<<20)
		q.Enqueue("a", []byte(`1`))
		q.Enqueue("a", []byte(`2`))
		sent, err := q.Flush(&fakePoster{status: code}, 10, time.Now())
		if err != nil || sent != 0 || q.Len() != 0 || q.TakeDropped() != 2 || q.TakeDropped() != 0 {
			t.Fatalf("code %d: sent=%d err=%v len=%d", code, sent, err, q.Len())
		}
	}
}

func TestEnqueueRejectsInvalidJSON(t *testing.T) {
	q := NewQueue(10, 1<<20)
	if q.Enqueue("a", []byte(`{bad`)) || q.Len() != 0 {
		t.Fatal("invalid JSON accepted")
	}
	if !q.Enqueue("a", []byte(`{}`)) {
		t.Fatal("valid refused")
	}
	if sent, err := q.Flush(&fakePoster{status: 202}, 10, time.Now()); err != nil || sent != 1 {
		t.Fatalf("sent=%d err=%v", sent, err)
	}
	if q.TakeDropped() != 1 {
		t.Fatal("invalid event not counted as dropped")
	}
}

func TestFlushNonPositiveMax(t *testing.T) {
	q := NewQueue(10, 1<<20)
	q.Enqueue("a", []byte(`1`))
	for _, m := range []int{0, -1} {
		if sent, err := q.Flush(&fakePoster{status: 202}, m, time.Now()); sent != 0 || err != nil || q.Len() != 1 {
			t.Fatalf("max=%d sent=%d err=%v", m, sent, err)
		}
	}
}

func TestEnqueueCopiesBuffer(t *testing.T) {
	q := NewQueue(10, 1<<20)
	buf := []byte(`{"a":1}`)
	q.Enqueue("a", buf)
	copy(buf, `{"a":2}`)
	p := &fakePoster{status: 202}
	q.Flush(p, 10, time.Now())
	zr, _ := gzip.NewReader(bytes.NewReader(p.bodies[0]))
	var b bytes.Buffer
	b.ReadFrom(zr)
	if !strings.Contains(b.String(), `{"a":1}`) {
		t.Fatalf("buffer aliased: %s", b.String())
	}
}

func TestQueueConcurrent(t *testing.T) {
	q := NewQueue(100000, 1<<30)
	var wg sync.WaitGroup
	var accepted atomic.Int64
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 200; j++ {
				if q.Enqueue("a", []byte(`1`)) {
					accepted.Add(1)
				}
			}
		}()
	}
	sent := 0
	for i := 0; i < 20; i++ {
		n, err := q.Flush(&fakePoster{status: 202}, 50, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		sent += n
	}
	wg.Wait()
	if int64(sent+q.Len()) != accepted.Load() {
		t.Fatalf("sent=%d len=%d accepted=%d", sent, q.Len(), accepted.Load())
	}
	n, err := q.Flush(&fakePoster{status: 202}, 100000, time.Now())
	if err != nil || n != int(accepted.Load())-sent || q.Len() != 0 {
		t.Fatalf("final n=%d err=%v len=%d", n, err, q.Len())
	}
}

// The real client returns (status, err) for non-2xx; a rejected batch must
// still be dropped so the next one flows.
func TestFlushDropsRejectedBatchWithRealClient(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			w.WriteHeader(http.StatusUnprocessableEntity)
			return
		}
		w.WriteHeader(http.StatusAccepted)
	}))
	defer srv.Close()
	cp := control.New(srv.URL, "tok", "test")

	q := NewQueue(10, 1<<20)
	q.Enqueue("a", []byte(`1`))
	if sent, err := q.Flush(cp, 1, time.Now()); err != nil || sent != 0 || q.Len() != 0 || q.TakeDropped() != 1 {
		t.Fatalf("422: sent=%d err=%v len=%d", sent, err, q.Len())
	}
	q.Enqueue("a", []byte(`2`))
	if sent, err := q.Flush(cp, 1, time.Now()); err != nil || sent != 1 || q.Len() != 0 {
		t.Fatalf("next: sent=%d err=%v len=%d", sent, err, q.Len())
	}
}
