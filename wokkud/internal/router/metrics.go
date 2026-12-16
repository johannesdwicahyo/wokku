package router

import (
	"bufio"
	"context"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"

	"wokku.cloud/wokkud/internal/vitals"
)

var hostLabel = regexp.MustCompile(`host="([^"]*)"`)

var (
	codeLabel = regexp.MustCompile(`code="(\d+)"`)
	leLabel   = regexp.MustCompile(`le="([^"]*)"`)
)

// HostTraffic is the per-host traffic summary shipped in the heartbeat.
type HostTraffic = vitals.HostTraffic

// trafficBounds are Caddy's default duration histogram bounds, in seconds.
var trafficBounds = []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10}

// HostRequests reads Caddy's per-host request counters from the admin API
// (wake-on-request idle detection). nil on any failure — the control plane
// treats a missing field as "no data" and never sleeps on it.
func (m *Manager) HostRequests(ctx context.Context) map[string]int64 {
	r, _, _ := m.Traffic(ctx)
	return r
}

// Traffic fetches /metrics once and returns per-host request totals, per-host
// status-class counts + duration histogram, and the histogram bounds.
// All nil on any failure.
func (m *Manager) Traffic(ctx context.Context) (map[string]int64, map[string]HostTraffic, []float64) {
	if m == nil {
		return nil, nil, nil
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, m.adminURL+"/metrics", nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, nil, nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, nil, nil
	}
	return parseTraffic(resp.Body)
}

// parseHostRequests sums caddy_http_requests_total across handlers per host
// label, dropping Caddy's "_other" catch-all bucket.
func parseHostRequests(r io.Reader) map[string]int64 {
	out, _, _ := parseTraffic(r)
	return out
}

// parseTraffic reads request totals plus the duration histogram, summed across
// handlers, methods and codes per host. Drops "_other" and 1xx codes.
func parseTraffic(r io.Reader) (map[string]int64, map[string]HostTraffic, []float64) {
	reqs := map[string]int64{}
	traffic := map[string]HostTraffic{}
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Text()
		isReq := strings.HasPrefix(line, "caddy_http_requests_total{")
		isBkt := strings.HasPrefix(line, "caddy_http_request_duration_seconds_bucket{")
		isSum := strings.HasPrefix(line, "caddy_http_request_duration_seconds_sum{")
		isCnt := strings.HasPrefix(line, "caddy_http_request_duration_seconds_count{")
		if !isReq && !isBkt && !isSum && !isCnt {
			continue
		}
		mm := hostLabel.FindStringSubmatch(line)
		if mm == nil || mm[1] == "" || mm[1] == "_other" {
			continue
		}
		host := mm[1]
		fields := strings.Fields(line)
		v, err := strconv.ParseFloat(fields[len(fields)-1], 64)
		if err != nil {
			continue
		}
		if isReq {
			reqs[host] += int64(v)
			continue
		}
		cm := codeLabel.FindStringSubmatch(line)
		if cm == nil || cm[1][0] == '1' {
			continue
		}
		t, ok := traffic[host]
		if !ok {
			t = HostTraffic{Classes: map[string]int64{}, Buckets: make([]int64, len(trafficBounds)+1)}
		}
		switch {
		case isBkt:
			lm := leLabel.FindStringSubmatch(line)
			if lm == nil {
				continue
			}
			idx := len(trafficBounds)
			if lm[1] != "+Inf" {
				le, err := strconv.ParseFloat(lm[1], 64)
				if err != nil {
					continue
				}
				idx = -1
				for i, b := range trafficBounds {
					if b == le {
						idx = i
					}
				}
				if idx < 0 {
					continue
				}
			}
			t.Buckets[idx] += int64(v)
		case isSum:
			t.Sum += v
		case isCnt:
			t.Count += int64(v)
			t.Classes[cm[1][:1]+"xx"] += int64(v)
		}
		traffic[host] = t
	}
	return reqs, traffic, trafficBounds
}
