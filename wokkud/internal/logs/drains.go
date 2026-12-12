package logs

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"wokku.cloud/wokkud/internal/control"
)

const (
	drainBuffer     = 1000
	drainBatchLines = 500
	drainFlushEvery = time.Second
	drainTimeout    = 10 * time.Second
	syslogBackoff   = time.Second // doubles per failure up to syslogMaxWait
	syslogMaxWait   = time.Minute
	maxErrLen       = 200
	syslogAppMax    = 48 // RFC 5424 APP-NAME limit
)

// Drains forwards each app's lines to its configured destinations. Each drain
// has one worker and a bounded buffer; Send never blocks, it counts drops.
type Drains struct {
	dialer   *net.Dialer
	tlsConf  *tls.Config // tests only (trust httptest's cert); nil = system roots
	hostname string

	mu     sync.RWMutex
	byApp  map[string][]*drain
	drains map[string]*drain // by ID
	wg     sync.WaitGroup
}

type drain struct {
	app     string
	cfg     control.DrainConfig
	ch      chan Line
	ctx     context.Context
	cancel  context.CancelFunc
	done    chan struct{}
	dropped atomic.Int64

	mu      sync.Mutex
	lastErr string
	lastOK  time.Time
}

// NewDrains uses dialer for every drain connection; nil means GuardedDialer(nil).
func NewDrains(dialer *net.Dialer) *Drains {
	if dialer == nil {
		dialer = GuardedDialer(nil)
	}
	host, err := os.Hostname()
	if err != nil || host == "" || strings.ContainsAny(host, " \t") {
		host = "-"
	}
	return &Drains{dialer: dialer, hostname: host, byApp: map[string][]*drain{}, drains: map[string]*drain{}}
}

// Send queues l for every drain of app without blocking.
func (d *Drains) Send(app string, l Line) {
	d.mu.RLock()
	defer d.mu.RUnlock()
	for _, dr := range d.byApp[app] {
		select {
		case dr.ch <- l:
		default:
			dr.dropped.Add(1)
		}
	}
}

// Configure replaces the drain set. Unchanged drains keep running (and their
// buffers and counters); removed or changed ones are stopped.
func (d *Drains) Configure(byApp map[string][]control.DrainConfig) {
	d.mu.Lock()
	defer d.mu.Unlock()
	next := map[string]*drain{}
	nextByApp := map[string][]*drain{}
	for app, cfgs := range byApp {
		for _, cfg := range cfgs {
			if _, dup := next[cfg.ID]; dup {
				continue
			}
			dr := d.drains[cfg.ID]
			if dr == nil || dr.app != app || dr.cfg != cfg {
				dr = d.start(app, cfg)
			}
			next[cfg.ID] = dr
			nextByApp[app] = append(nextByApp[app], dr)
		}
	}
	for id, dr := range d.drains {
		if next[id] != dr {
			dr.cancel()
		}
	}
	d.drains, d.byApp = next, nextByApp
}

// Status returns one entry per configured drain, sorted by ID.
func (d *Drains) Status() []control.DrainStatus {
	d.mu.RLock()
	defer d.mu.RUnlock()
	out := make([]control.DrainStatus, 0, len(d.drains))
	for _, dr := range d.drains {
		dr.mu.Lock()
		out = append(out, control.DrainStatus{ID: dr.cfg.ID, LastError: dr.lastErr, LastSuccessAt: dr.lastOK, Dropped: int(dr.dropped.Load())})
		dr.mu.Unlock()
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// Close stops every drain (aborting in-flight sends) and waits for the workers.
func (d *Drains) Close() {
	d.Configure(nil)
	d.wg.Wait()
}

func (d *Drains) start(app string, cfg control.DrainConfig) *drain {
	ctx, cancel := context.WithCancel(context.Background())
	dr := &drain{app: app, cfg: cfg, ch: make(chan Line, drainBuffer), ctx: ctx, cancel: cancel, done: make(chan struct{})}
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		defer close(dr.done)
		d.run(dr)
	}()
	return dr
}

func (d *Drains) run(dr *drain) {
	u, err := url.Parse(dr.cfg.URL)
	switch {
	case err != nil || u.Host == "":
		d.discard(dr, "invalid drain url")
	case dr.cfg.Kind == "https" && u.Scheme == "https":
		d.runHTTPS(dr)
	case dr.cfg.Kind == "syslog" && u.Scheme == "syslog+tls":
		d.runSyslog(dr, u)
	default:
		d.discard(dr, "unsupported drain: kind must be https (https://) or syslog (syslog+tls://)")
	}
}

// discard keeps an unusable drain's error visible and counts its lines as dropped.
func (d *Drains) discard(dr *drain, msg string) {
	dr.fail(errors.New(msg), 0)
	for {
		select {
		case <-dr.ctx.Done():
			return
		case <-dr.ch:
			dr.dropped.Add(1)
		}
	}
}

// next blocks for one line then takes whatever else is buffered, up to max.
// Returns nil when the drain is stopped.
func (dr *drain) next(batch []Line, max int, flush <-chan time.Time) []Line {
	for len(batch) < max {
		if len(batch) > 0 {
			select {
			case l := <-dr.ch:
				batch = append(batch, l)
				continue
			default:
			}
			if flush == nil {
				return batch
			}
		}
		select {
		case <-dr.ctx.Done():
			return nil
		case l := <-dr.ch:
			batch = append(batch, l)
		case <-flush:
			if len(batch) > 0 {
				return batch
			}
		}
	}
	return batch
}

func (dr *drain) fail(err error, lines int) {
	dr.dropped.Add(int64(lines))
	var ue *url.Error
	if errors.As(err, &ue) {
		err = ue.Err // url.Error's message carries the URL, which may hold credentials
	}
	msg := err.Error()
	if len(msg) > maxErrLen {
		cut := maxErrLen
		for cut > 0 && !utf8.RuneStart(msg[cut]) {
			cut--
		}
		msg = msg[:cut]
	}
	dr.mu.Lock()
	dr.lastErr = msg
	dr.mu.Unlock()
}

func (dr *drain) ok() {
	dr.mu.Lock()
	dr.lastErr, dr.lastOK = "", time.Now()
	dr.mu.Unlock()
}

func (d *Drains) tlsConfig(serverName string) *tls.Config {
	c := &tls.Config{MinVersion: tls.VersionTLS12}
	if d.tlsConf != nil {
		c = d.tlsConf.Clone()
	}
	c.ServerName = serverName
	return c
}

func (d *Drains) runHTTPS(dr *drain) {
	client := &http.Client{
		Timeout: drainTimeout,
		Transport: &http.Transport{
			Proxy:               nil, // never honour HTTP(S)_PROXY: it would bypass the address guard
			DialContext:         d.dialer.DialContext,
			TLSClientConfig:     d.tlsConfig(""),
			TLSHandshakeTimeout: drainTimeout,
			ForceAttemptHTTP2:   true,
			MaxIdleConns:        1,
			IdleConnTimeout:     90 * time.Second,
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	defer client.CloseIdleConnections()
	tick := time.NewTicker(drainFlushEvery)
	defer tick.Stop()
	var batch []Line
	for {
		if batch = dr.next(batch[:0], drainBatchLines, tick.C); batch == nil {
			return
		}
		if err := d.post(dr, client, batch); err != nil {
			if dr.ctx.Err() != nil {
				return
			}
			dr.fail(err, len(batch))
		} else {
			dr.ok()
		}
	}
}

func (d *Drains) post(dr *drain, client *http.Client, batch []Line) error {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	for _, l := range batch {
		if err := enc.Encode(l); err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(dr.ctx, http.MethodPost, dr.cfg.URL, &buf)
	if err != nil {
		return errors.New("invalid drain url")
	}
	req.Header.Set("Content-Type", "application/x-ndjson")
	if dr.cfg.Token != "" {
		req.Header.Set("Authorization", "Bearer "+dr.cfg.Token)
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	switch {
	case resp.StatusCode >= 300 && resp.StatusCode < 400:
		return fmt.Errorf("redirect not followed (HTTP %d)", resp.StatusCode)
	case resp.StatusCode >= 400:
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return nil
}

func (d *Drains) runSyslog(dr *drain, u *url.URL) {
	addr := u.Host
	if u.Port() == "" {
		addr = net.JoinHostPort(u.Hostname(), "6514")
	}
	dialer := &tls.Dialer{NetDialer: d.dialer, Config: d.tlsConfig(u.Hostname())}
	var conn net.Conn
	unwatch := func() bool { return false }
	closeConn := func() {
		unwatch()
		conn.Close()
		conn = nil
	}
	defer func() {
		if conn != nil {
			closeConn()
		}
	}()
	wait := syslogBackoff
	var batch []Line
	for {
		if batch = dr.next(batch[:0], drainBatchLines, nil); batch == nil {
			return
		}
		var buf bytes.Buffer
		for _, l := range batch {
			buf.Write(syslogFrame(d.hostname, dr.app, l))
		}
		err := error(nil)
		if conn == nil {
			if conn, err = dialer.DialContext(dr.ctx, "tcp", addr); err == nil {
				c := conn
				unwatch = context.AfterFunc(dr.ctx, func() { c.Close() }) // Close unblocks a stuck Write
			}
		}
		if err == nil {
			conn.SetWriteDeadline(time.Now().Add(drainTimeout))
			if _, err = conn.Write(buf.Bytes()); err != nil {
				closeConn()
			}
		}
		if err == nil {
			dr.ok()
			wait = syslogBackoff
			continue
		}
		if dr.ctx.Err() != nil {
			return
		}
		dr.fail(err, len(batch))
		select { // lines arriving meanwhile wait in (or overflow) the buffer
		case <-dr.ctx.Done():
			return
		case <-time.After(wait):
		}
		wait = min(wait*2, syslogMaxWait)
	}
}

// syslogFrame encodes l as RFC 5424 (facility local0) with RFC 6587 octet-counting.
func syslogFrame(hostname, app string, l Line) []byte {
	pri := 134 // local0.info
	switch l.L {
	case "error", "fatal":
		pri = 131
	case "warn":
		pri = 132
	}
	ts := "-"
	if !l.T.IsZero() {
		ts = l.T.UTC().Format("2006-01-02T15:04:05.999999Z07:00") // RFC 5424: at most 6 fraction digits
	}
	if app == "" || strings.ContainsAny(app, " \t") {
		app = "-"
	}
	if len(app) > syslogAppMax {
		app = app[:syslogAppMax]
	}
	msg := fmt.Sprintf("<%d>1 %s %s %s - - - %s", pri, ts, hostname, app, l.M)
	return []byte(fmt.Sprintf("%d %s", len(msg), msg))
}
