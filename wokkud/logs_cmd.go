// wokkud/logs_cmd.go
// `wokkud logs` — the log unit (wokkud-logs.service): follows app containers,
// writes gzip NDJSON blocks, uploads them, forwards to drains, prunes the disk.
// A separate process so a log flood can never starve the agent's heartbeat.
package main

import (
	"context"
	"fmt"
	"log"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"sync"
	"syscall"
	"time"

	"github.com/docker/docker/client"

	"wokku.cloud/wokkud/internal/config"
	"wokku.cloud/wokkud/internal/control"
	"wokku.cloud/wokkud/internal/logs"
)

const (
	logsDefaultRoot  = "/var/lib/wokku/logs"
	logsDefaultCap   = int64(5 << 30)
	logsRate         = 200
	logsBurst        = 2000
	logsDefaultDays  = 7
	logsUploadMax    = 100 // per 10 s tick = 600/min: inside agent/logs 1200/min, and 600 + the agent's 600 fit agent/ip 1500/min
	logsFinalTimeout = 20 * time.Second
)

// logsMain is `wokkud logs`; it returns the process exit code.
func logsMain() int {
	cfg, err := config.Load()
	if err != nil {
		fmt.Fprintln(os.Stderr, "wokkud logs:", err)
		return 1
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	cli, err := client.NewClientWithOpts(client.FromEnv, client.WithAPIVersionNegotiation())
	if err != nil {
		fmt.Fprintln(os.Stderr, "wokkud logs: docker:", err)
		return 1 // systemd restarts us
	}
	defer cli.Close()
	if err := runLogs(ctx, cfg, control.New(cfg.URL, cfg.Token, Version), cli); err != nil {
		fmt.Fprintln(os.Stderr, "wokkud logs:", err)
		return 1
	}
	return 0
}

func runLogs(ctx context.Context, cfg config.Config, cp *control.Client, api logs.DockerAPI) error {
	root := os.Getenv("WOKKUD_LOGS_DIR")
	if root == "" {
		root = logsDefaultRoot
	}
	capBytes := logsDefaultCap
	if v, err := strconv.ParseInt(os.Getenv("WOKKUD_LOGS_CAP_BYTES"), 10, 64); err == nil && v > 0 {
		capBytes = v
	}
	if err := os.MkdirAll(root, 0o755); err != nil {
		return err
	}

	w := logs.NewWriter(root, time.Now)
	if n, err := w.Salvage(); err != nil || n > 0 {
		log.Printf("wokkud logs: salvaged %d lines from crashed blocks (err=%v)", n, err)
	}
	lim := logs.NewLimiter(logsRate, logsBurst, time.Now)
	drains := newLogDrains(cfg.URL)
	col := logs.NewCollector(api, w, lim, drains, filepath.Join(root, ".cursors"))

	etag := ""
	retention := map[string]int{}
	refreshConfig := func() {
		c, tag, changed, err := cp.GetLogsConfig(etag)
		if err != nil {
			log.Printf("wokkud logs: config: %v", err) // drains keep their last config
			return
		}
		if !changed {
			return
		}
		etag = tag
		byApp := map[string][]control.DrainConfig{}
		next := map[string]int{}
		for app, a := range c.Apps {
			byApp[app] = a.Drains
			if a.RateLimit > 0 && a.Burst > 0 {
				lim.SetRate(app, a.RateLimit, a.Burst)
			}
			if a.RetentionDays > 0 {
				next[app] = a.RetentionDays
			}
		}
		drains.Configure(byApp)
		retention = next
	}
	upload := func() {
		if _, err := logs.UploadPending(root, cp, logsUploadMax); err != nil {
			log.Printf("wokkud logs: upload: %v", err)
		}
	}
	flush := func() {
		if err := col.DropMarkers(); err != nil {
			log.Printf("wokkud logs: drop markers: %v", err)
		}
		if _, err := w.FlushDue(); err != nil {
			log.Printf("wokkud logs: flush: %v", err)
		}
	}

	// Config before the first prune so per-app retention applies.
	refreshConfig()
	pruned := logs.Prune(root, retention, logsDefaultDays, capBytes, time.Now())

	collected := make(chan struct{})
	go func() {
		defer close(collected)
		col.Run(ctx)
	}()

	log.Printf("wokkud logs %s → %s, blocks in %s", Version, cfg.URL, root)
	flushT, uploadT := time.NewTicker(5*time.Second), time.NewTicker(10*time.Second)
	configT, statusT, pruneT := time.NewTicker(30*time.Second), time.NewTicker(time.Minute), time.NewTicker(time.Hour)
	defer flushT.Stop()
	defer uploadT.Stop()
	defer configT.Stop()
	defer statusT.Stop()
	defer pruneT.Stop()
	// ponytail: one loop, so uploads, prunes and flushes never race each other;
	// a slow upload batch only delays the next flush (blocks still cap at 4 MiB).
	for ctx.Err() == nil {
		select {
		case <-ctx.Done():
		case <-flushT.C:
			flush()
		case <-uploadT.C:
			upload()
		case <-configT.C:
			refreshConfig()
		case <-statusT.C:
			// dropped stays empty: DropMarkers consumes the limiter's counts, and
			// the marker lines already record them in the app's own logs.
			st := control.LogsStatus{Drains: drains.Status(), Dropped: map[string]int{},
				DiskBytes: pruned.DiskBytes, PrunedUnuploaded: pruned.DeletedUnuploaded}
			if err := cp.PostLogsStatus(st); err != nil {
				log.Printf("wokkud logs: status: %v", err)
			}
		case <-pruneT.C:
			pruned = logs.Prune(root, retention, logsDefaultDays, capBytes, time.Now())
			if pruned.DeletedUnuploaded > 0 {
				log.Printf("wokkud logs: over the %d-byte cap: pruned %d un-uploaded blocks", capBytes, pruned.DeletedUnuploaded)
			}
		}
	}

	// Shutdown. Run must return (final cursors saved, no more Adds) before CloseAll.
	log.Println("wokkud logs: shutting down")
	<-collected
	if err := col.DropMarkers(); err != nil {
		log.Printf("wokkud logs: drop markers: %v", err)
	}
	if _, err := w.CloseAll(); err != nil {
		log.Printf("wokkud logs: close: %v", err)
	}
	drains.Close()
	final := make(chan struct{})
	go func() {
		defer close(final)
		upload()
	}()
	select {
	case <-final:
	case <-time.After(logsFinalTimeout):
		log.Println("wokkud logs: final upload timed out; the rest goes next start")
	}
	return nil
}

// newLogDrains builds the drain forwarder with the address guard: never to
// internal ranges, this host's own IPs, or the control plane's.
func newLogDrains(controlURL string) *logs.Drains {
	return logs.NewDrains(logs.GuardedDialer(drainGuardExtra(controlURL)))
}

// drainGuardExtra returns the host's interface IPs plus the control-plane
// host's resolved IPs, refreshed at most once a minute. A failed lookup keeps
// the previous control-plane IPs.
func drainGuardExtra(controlURL string) func() []netip.Addr {
	host := ""
	if u, err := url.Parse(controlURL); err == nil {
		host = u.Hostname()
	}
	var mu sync.Mutex
	var cached, cpIPs []netip.Addr
	var at time.Time
	return func() []netip.Addr {
		mu.Lock()
		defer mu.Unlock()
		if !at.IsZero() && time.Since(at) < time.Minute {
			return cached
		}
		var out []netip.Addr
		if addrs, err := net.InterfaceAddrs(); err == nil {
			for _, a := range addrs {
				if n, ok := a.(*net.IPNet); ok {
					if ip, ok := netip.AddrFromSlice(n.IP); ok {
						out = append(out, ip.Unmap())
					}
				}
			}
		}
		if host != "" {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			if ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host); err == nil {
				cpIPs = nil
				for _, ip := range ips {
					cpIPs = append(cpIPs, ip.Unmap())
				}
			}
			cancel()
		}
		cached, at = append(out, cpIPs...), time.Now()
		return cached
	}
}
