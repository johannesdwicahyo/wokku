package logs

import (
	"sync"
	"time"
)

// Limiter is a per-app token bucket capping log lines per second so one
// noisy app can't flood the host. Safe for concurrent use.
type Limiter struct {
	mu       sync.Mutex
	now      func() time.Time
	defRate  float64
	defBurst int
	apps     map[string]*bucket
}

type bucket struct {
	rate    float64
	burst   int
	tokens  float64
	last    time.Time
	dropped int
}

// NewLimiter returns a limiter whose unseen apps start with rate and burst.
func NewLimiter(rate float64, burst int, now func() time.Time) *Limiter {
	return &Limiter{now: now, defRate: rate, defBurst: burst, apps: map[string]*bucket{}}
}

// ponytail: map grows with the number of apps seen on this host (bounded in practice); add eviction if that ever changes.
func (l *Limiter) get(app string) *bucket {
	b, ok := l.apps[app]
	if !ok {
		b = &bucket{rate: l.defRate, burst: l.defBurst, tokens: float64(l.defBurst), last: l.now()}
		l.apps[app] = b
	}
	return b
}

// Allow reports whether one line from app may pass, consuming a token if so.
// Denied lines are counted for TakeDropped.
func (l *Limiter) Allow(app string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	b := l.get(app)
	now := l.now()
	b.tokens += now.Sub(b.last).Seconds() * b.rate
	if b.tokens > float64(b.burst) {
		b.tokens = float64(b.burst)
	}
	b.last = now
	if b.tokens >= 1 {
		b.tokens--
		return true
	}
	b.dropped++
	return false
}

// SetRate updates app's limits, keeping its dropped count.
func (l *Limiter) SetRate(app string, rate float64, burst int) {
	l.mu.Lock()
	defer l.mu.Unlock()
	b := l.get(app)
	b.rate = rate
	b.burst = burst
	if b.tokens > float64(burst) {
		b.tokens = float64(burst)
	}
}

// TakeDropped returns how many lines app had denied since the last call, and resets the count.
func (l *Limiter) TakeDropped(app string) int {
	l.mu.Lock()
	defer l.mu.Unlock()
	b := l.get(app)
	n := b.dropped
	b.dropped = 0
	return n
}
