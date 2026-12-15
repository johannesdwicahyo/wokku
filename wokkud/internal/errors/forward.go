package errintake

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"sync"
	"time"
)

// Poster is satisfied by *control.Client.
type Poster interface {
	PostErrorEvents(gz []byte) (int, error)
}

type queued struct {
	appID string
	at    time.Time
	ev    []byte
}

// Queue is a bounded in-memory FIFO of scrubbed events awaiting forwarding.
type Queue struct {
	maxEvents int
	maxBytes  int64
	now       func() time.Time // stamps received_at at Enqueue; tests override

	mu      sync.Mutex
	items   []queued
	bytes   int64
	dropped int
}

var _ Enqueuer = (*Queue)(nil)

func NewQueue(maxEvents int, maxBytes int64) *Queue {
	return &Queue{maxEvents: maxEvents, maxBytes: maxBytes, now: time.Now}
}

// Enqueue returns false when either bound would be exceeded.
func (q *Queue) Enqueue(appID string, ev []byte) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	if !json.Valid(ev) { // would fail to encode and wedge every Flush
		q.dropped++
		return false
	}
	if len(q.items) >= q.maxEvents || q.bytes+int64(len(ev)) > q.maxBytes {
		return false
	}
	q.items = append(q.items, queued{appID, q.now().UTC(), bytes.Clone(ev)})
	q.bytes += int64(len(ev))
	return true
}

func (q *Queue) Len() int {
	q.mu.Lock()
	defer q.mu.Unlock()
	return len(q.items)
}

// TakeDropped returns and resets the count of events dropped as invalid or
// rejected by the control plane.
func (q *Queue) TakeDropped() int {
	q.mu.Lock()
	defer q.mu.Unlock()
	n := q.dropped
	q.dropped = 0
	return n
}

type line struct {
	AppID      string          `json:"app_id"`
	ReceivedAt string          `json:"received_at"`
	Event      json.RawMessage `json:"event"`
}

// Flush posts up to max events as one gzip NDJSON batch. Events leave the
// queue only on 2xx, or on 400/413/422 (dropped, counted). Anything else
// returns an error and keeps them. The lock is not held during the post.
// Single flusher only: concurrent Flush calls would double-remove the head.
// The now argument is unused (received_at is stamped at Enqueue).
func (q *Queue) Flush(p Poster, max int, _ time.Time) (int, error) {
	q.mu.Lock()
	n := min(max, len(q.items))
	if n <= 0 {
		q.mu.Unlock()
		return 0, nil
	}
	batch := append([]queued(nil), q.items[:n]...)
	q.mu.Unlock()

	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	enc := json.NewEncoder(zw) // Encode appends the newline
	for _, it := range batch {
		if err := enc.Encode(line{it.appID, it.at.Format(time.RFC3339Nano), it.ev}); err != nil {
			return 0, err
		}
	}
	if err := zw.Close(); err != nil {
		return 0, err
	}

	// Status first: the client returns an error alongside a non-2xx status.
	status, err := p.PostErrorEvents(buf.Bytes())
	rejected := status == 400 || status == 413 || status == 422
	if !rejected {
		if err != nil {
			return 0, err
		}
		if status < 200 || status > 299 {
			return 0, fmt.Errorf("errors/events: status %d", status)
		}
	}

	q.mu.Lock()
	defer q.mu.Unlock()
	for _, it := range q.items[:n] {
		q.bytes -= int64(len(it.ev))
	}
	q.items = append([]queued(nil), q.items[n:]...)
	if rejected {
		q.dropped += n
		return 0, nil
	}
	return n, nil
}
