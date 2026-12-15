// `wokkud errors` — the error-intake unit (wokkud-errors.service): a
// Sentry-compatible endpoint on loopback that scrubs events and forwards them
// to the control plane. A separate process so an error flood can never starve
// the agent's heartbeat.
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"wokku.cloud/wokkud/internal/config"
	"wokku.cloud/wokkud/internal/control"
	errintake "wokku.cloud/wokkud/internal/errors"
)

const (
	errorsDefaultAddr  = "127.0.0.1:9781"
	errorsMaxEvents    = 1000
	errorsMaxBytes     = 32 << 20
	errorsBatch        = 100
	errorsMaxInflight  = 8
	errorsBackoffStart = 5 * time.Second
	errorsBackoffMax   = 5 * time.Minute
	errorsFinalTimeout = 20 * time.Second
)

// errorsOpts holds the loop intervals; tests shrink them.
type errorsOpts struct {
	Addr                         string
	Flush, Config, Status, Watch time.Duration
}

func errorsMain() int {
	cfg, err := config.Load()
	if err != nil {
		fmt.Fprintln(os.Stderr, "wokkud errors:", err)
		return 1
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := runErrors(ctx, cfg, control.New(cfg.URL, cfg.Token, Version)); err != nil {
		fmt.Fprintln(os.Stderr, "wokkud errors:", err)
		return 1
	}
	return 0
}

func runErrors(ctx context.Context, cfg config.Config, cp *control.Client) error {
	addr := os.Getenv("WOKKUD_ERRORS_ADDR")
	if addr == "" {
		addr = errorsDefaultAddr
	}
	return runErrorsOpts(ctx, cfg, cp, errorsOpts{Addr: addr, Flush: 5 * time.Second,
		Config: 30 * time.Second, Status: time.Minute, Watch: time.Second})
}

// limitInflight answers 503 at once, body unread, when n requests are in flight.
func limitInflight(h http.Handler, n int) http.Handler {
	sem := make(chan struct{}, n)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case sem <- struct{}{}:
			defer func() { <-sem }()
			h.ServeHTTP(w, r)
		default:
			http.Error(w, "busy", http.StatusServiceUnavailable)
		}
	})
}

func runErrorsOpts(ctx context.Context, cfg config.Config, cp *control.Client, o errorsOpts) error {
	q := errintake.NewQueue(errorsMaxEvents, errorsMaxBytes)
	in := errintake.NewIntake(q, time.Now) // disabled (503) until the first config

	srv := &http.Server{Addr: o.Addr, Handler: limitInflight(in, errorsMaxInflight),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second,
		WriteTimeout: 15 * time.Second, IdleTimeout: 60 * time.Second}
	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.ListenAndServe() }()

	etag := ""
	refreshConfig := func() {
		c, tag, changed, err := cp.GetErrorsConfig(etag)
		if err != nil {
			log.Printf("wokkud errors: config: %v", err) // keep the last config
			return
		}
		if !changed {
			return
		}
		etag = tag
		keys := make([]errintake.AppKey, 0, len(c.Apps))
		for _, a := range c.Apps {
			keys = append(keys, errintake.AppKey{AppID: a.AppID, ProjectID: strconv.FormatInt(a.ProjectID, 10), PublicKey: a.PublicKey,
				PerSecond: a.PerSecond, Burst: a.Burst, OverMonthlyCap: a.OverMonthlyCap})
		}
		in.SetConfig(c.Enabled, keys)
	}
	postStatus := func() { postErrorsStatus(in.Counters, q, cp.PostErrorsStatus) }
	// Single flusher (Queue.Flush requires it): errors double the wait, 5s..5min.
	backoff, holdUntil := time.Duration(0), time.Time{}
	flush := func(force bool) {
		if !force && time.Now().Before(holdUntil) {
			return
		}
		if _, err := q.Flush(cp, errorsBatch, time.Now()); err != nil {
			backoff = min(max(backoff*2, errorsBackoffStart), errorsBackoffMax)
			holdUntil = time.Now().Add(backoff)
			log.Printf("wokkud errors: flush: %v (retry in %s)", err, backoff)
			return
		}
		backoff, holdUntil = 0, time.Time{}
	}

	refreshConfig()
	log.Printf("wokkud errors %s → %s, listening on %s", Version, cfg.URL, o.Addr)
	flushT, watchT := time.NewTicker(o.Flush), time.NewTicker(o.Watch)
	configT, statusT := time.NewTicker(o.Config), time.NewTicker(o.Status)
	defer flushT.Stop()
	defer watchT.Stop()
	defer configT.Stop()
	defer statusT.Stop()
	for ctx.Err() == nil {
		select {
		case <-ctx.Done():
		case err := <-serveErr:
			return err // e.g. address in use; systemd restarts us
		case <-flushT.C:
			flush(false)
		case <-watchT.C:
			if q.Len() >= errorsBatch {
				flush(false)
			}
		case <-configT.C:
			refreshConfig()
		case <-statusT.C:
			postStatus()
		}
	}

	log.Println("wokkud errors: shutting down")
	sctx, cancel := context.WithTimeout(context.Background(), errorsFinalTimeout)
	defer cancel()
	if err := srv.Shutdown(sctx); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Printf("wokkud errors: shutdown: %v", err)
	}
	for q.Len() > 0 && sctx.Err() == nil {
		before := q.Len()
		flush(true)
		if q.Len() >= before {
			break // control plane unreachable; the rest is lost with the process
		}
	}
	postStatus()
	return nil
}

// postErrorsStatus reports the counts since the last successful post; on
// failure they go back into c so the next post carries them.
func postErrorsStatus(c *errintake.Counters, q *errintake.Queue, post func(control.ErrorsStatus) error) {
	if n := q.TakeDropped(); n > 0 {
		c.Add(nil, map[string]map[string]int{"_host": {"upstream": n}})
	}
	acc, dropped := c.Snapshot()
	if len(acc) == 0 && len(dropped) == 0 {
		return
	}
	if err := post(control.ErrorsStatus{Accepted: acc, Dropped: dropped}); err != nil {
		c.Add(acc, dropped)
		log.Printf("wokkud errors: status: %v (kept for the next post)", err)
	}
}
