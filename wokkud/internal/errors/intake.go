package errintake

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"crypto/subtle"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"

	"wokku.cloud/wokkud/internal/logs"
)

const (
	maxBody    = 1 << 20    // compressed request body
	maxInflate = 5 << 20    // decompressed body
	maxItem    = 1 << 20    // one event item
	maxEvent   = 200 * 1024 // forwarded event, after scrub + trim
	defRate    = 10.0
	defBurst   = 50
)

var (
	routeRe   = regexp.MustCompile(`^/api/([^/]+)/(envelope|store)/?$`)
	sentryKey = regexp.MustCompile(`(?:^|[\s,])sentry_key=([^,\s]+)`)
)

// AppKey is one app's intake credentials and limits, from the control plane.
// ProjectID is the numeric DSN path segment; AppID (UUID) keys everything else.
type AppKey struct {
	AppID, ProjectID, PublicKey string
	PerSecond                   float64
	Burst                       int
	OverMonthlyCap              bool
}

// Enqueuer takes a scrubbed event for forwarding; false means the queue is full.
type Enqueuer interface {
	Enqueue(appID string, ev []byte) bool
}

// Counters tracks per-app accepted and dropped events. Safe for concurrent use.
type Counters struct {
	mu       sync.Mutex
	accepted map[string]int
	dropped  map[string]map[string]int
}

func (c *Counters) accept(app string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.accepted == nil {
		c.accepted = map[string]int{}
	}
	c.accepted[app]++
}

func (c *Counters) drop(app, reason string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.dropped == nil {
		c.dropped = map[string]map[string]int{}
	}
	if c.dropped[app] == nil {
		c.dropped[app] = map[string]int{}
	}
	c.dropped[app][reason]++
}

// Add merges counts back in, e.g. a snapshot whose status post failed.
func (c *Counters) Add(accepted map[string]int, dropped map[string]map[string]int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.accepted == nil {
		c.accepted = map[string]int{}
	}
	if c.dropped == nil {
		c.dropped = map[string]map[string]int{}
	}
	for app, n := range accepted {
		c.accepted[app] += n
	}
	for app, reasons := range dropped {
		if c.dropped[app] == nil {
			c.dropped[app] = map[string]int{}
		}
		for r, n := range reasons {
			c.dropped[app][r] += n
		}
	}
}

// Snapshot returns the counts since the last call and resets them.
func (c *Counters) Snapshot() (accepted map[string]int, dropped map[string]map[string]int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	accepted, dropped = c.accepted, c.dropped
	c.accepted, c.dropped = nil, nil
	if accepted == nil {
		accepted = map[string]int{}
	}
	if dropped == nil {
		dropped = map[string]map[string]int{}
	}
	return
}

// Intake is the Sentry-compatible HTTP handler.
type Intake struct {
	Counters *Counters
	q        Enqueuer
	lim      *logs.Limiter

	mu      sync.RWMutex
	enabled bool
	apps    map[string]AppKey // by ProjectID
}

func NewIntake(q Enqueuer, now func() time.Time) *Intake {
	return &Intake{Counters: &Counters{}, q: q, lim: logs.NewLimiter(defRate, defBurst, now)}
}

// SetConfig replaces the enabled flag and the app set.
func (i *Intake) SetConfig(enabled bool, apps []AppKey) {
	m := make(map[string]AppKey, len(apps))
	for _, a := range apps {
		if a.PerSecond <= 0 || a.Burst <= 0 {
			a.PerSecond, a.Burst = defRate, defBurst
		}
		m[a.ProjectID] = a
		i.lim.SetRate(a.AppID, a.PerSecond, a.Burst)
	}
	i.mu.Lock()
	i.enabled, i.apps = enabled, m
	i.mu.Unlock()
}

func (i *Intake) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	i.mu.RLock()
	enabled, apps := i.enabled, i.apps
	i.mu.RUnlock()
	if !enabled {
		http.Error(w, "disabled", http.StatusServiceUnavailable)
		return
	}
	m := routeRe.FindStringSubmatch(r.URL.Path)
	if m == nil || r.Method != http.MethodPost {
		http.NotFound(w, r)
		return
	}
	app, known := apps[m[1]]
	appID, kind := app.AppID, m[2]
	if !known {
		http.Error(w, "unauthorized", http.StatusUnauthorized) // before reading the body
		return
	}
	authFail := func() {
		if known {
			i.Counters.drop(appID, "auth")
		}
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}
	authed := func(key string) bool {
		return known && key != "" && subtle.ConstantTimeCompare([]byte(key), []byte(app.PublicKey)) == 1
	}

	// Key lookup order: X-Sentry-Auth, query, then the envelope dsn (needs the body).
	key := ""
	if km := sentryKey.FindStringSubmatch(r.Header.Get("X-Sentry-Auth")); km != nil {
		key = km[1]
	} else {
		key = r.URL.Query().Get("sentry_key")
	}
	if key != "" && !authed(key) {
		authFail()
		return
	}

	body, status := readBody(r)
	if status != 0 {
		if status == http.StatusRequestEntityTooLarge && known {
			i.Counters.drop(appID, "size")
		}
		http.Error(w, http.StatusText(status), status)
		return
	}

	var events [][]byte
	var firstID string
	if kind == "store" {
		events = [][]byte{body}
	} else {
		hdr, items, err := ParseEnvelope(body)
		if err != nil {
			http.Error(w, "bad envelope", http.StatusBadRequest)
			return
		}
		if key == "" {
			dsn, _ := hdr["dsn"].(string)
			if u, err := url.Parse(dsn); err == nil && u.User != nil {
				key = u.User.Username()
			}
			if !authed(key) {
				authFail()
				return
			}
		}
		firstID, _ = hdr["event_id"].(string)
		for _, it := range items {
			if it.Type == "event" {
				events = append(events, it.Payload)
			}
		}
	}
	if key == "" || !authed(key) {
		authFail()
		return
	}

	for _, e := range events {
		if len(e) > maxItem {
			i.Counters.drop(appID, "size")
			http.Error(w, "event too large", http.StatusRequestEntityTooLarge)
			return
		}
	}

	accepted, refused := 0, 0
	acceptedID := ""
	for _, raw := range events {
		ev, err := decodeObj(raw) // same parse as ParseStore
		if err != nil {
			http.Error(w, "bad event", http.StatusBadRequest)
			return
		}
		if !i.lim.Allow(appID) {
			i.Counters.drop(appID, "rate")
			refused++
			continue
		}
		if app.OverMonthlyCap {
			i.Counters.drop(appID, "monthly_cap")
			refused++
			continue
		}
		id := EventID(ev)
		ev["event_id"] = id
		accepted++
		if acceptedID == "" {
			acceptedID = id
		}
		if l := EventLevel(ev); l == "debug" || l == "info" {
			i.Counters.accept(appID)
			continue
		}
		Scrub(ev)
		out := Trim(ev, maxEvent)
		if len(out) > maxEvent {
			i.Counters.drop(appID, "size")
			http.Error(w, "event too large", http.StatusRequestEntityTooLarge)
			return
		}
		if i.q.Enqueue(appID, out) {
			i.Counters.accept(appID)
		} else {
			i.Counters.drop(appID, "buffer") // 200 so the SDK doesn't retry
		}
	}

	if accepted == 0 && refused > 0 {
		w.Header().Set("Retry-After", "60")
		w.Header().Set("X-Sentry-Rate-Limits", "60:error:project")
		http.Error(w, "rate limited", http.StatusTooManyRequests)
		return
	}
	id := acceptedID
	if id == "" {
		id = firstID
	}
	resp, _ := json.Marshal(map[string]string{"id": id})
	w.Header().Set("Content-Type", "application/json")
	w.Write(resp)
}

// readBody reads at most maxBody bytes off the wire and maxInflate after
// decompression. A non-zero status means reject with that code.
func readBody(r *http.Request) ([]byte, int) {
	if r.ContentLength > maxBody {
		return nil, http.StatusRequestEntityTooLarge
	}
	raw, err := io.ReadAll(io.LimitReader(r.Body, maxBody+1))
	if err != nil {
		return nil, http.StatusBadRequest
	}
	if len(raw) > maxBody {
		return nil, http.StatusRequestEntityTooLarge
	}
	var rd io.Reader
	switch strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Encoding"))) {
	case "", "identity":
		return raw, 0
	case "gzip":
		zr, err := gzip.NewReader(bytes.NewReader(raw))
		if err != nil {
			return nil, http.StatusBadRequest
		}
		rd = zr
	case "deflate":
		zr, err := zlib.NewReader(bytes.NewReader(raw))
		if err != nil {
			return nil, http.StatusBadRequest
		}
		rd = zr
	default:
		return nil, http.StatusUnsupportedMediaType
	}
	out, err := io.ReadAll(io.LimitReader(rd, maxInflate+1))
	if len(out) > maxInflate {
		return nil, http.StatusRequestEntityTooLarge
	}
	if err != nil {
		return nil, http.StatusBadRequest
	}
	return out, 0
}
