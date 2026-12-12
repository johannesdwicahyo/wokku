package logs

import (
	"sync"
	"testing"
	"time"
)

func TestLimiterBurstThenRate(t *testing.T) {
	now := time.Unix(1000, 0)
	clock := func() time.Time { return now }
	l := NewLimiter(200, 2000, clock)

	allowed := 0
	for i := 0; i < 2001; i++ {
		if l.Allow("a") {
			allowed++
		}
	}
	if allowed != 2000 {
		t.Fatalf("burst: allowed %d, want 2000", allowed)
	}
	if l.Allow("a") {
		t.Fatal("2001st call at same instant should be denied")
	}

	now = now.Add(time.Second)
	allowed = 0
	for i := 0; i < 500; i++ {
		if l.Allow("a") {
			allowed++
		}
	}
	if allowed != 200 {
		t.Fatalf("after 1s: allowed %d, want 200", allowed)
	}

	if got := l.TakeDropped("a"); got != 302 {
		// 2 denied at burst (2001st + explicit check) + 300 denied after refill
		t.Fatalf("TakeDropped = %d, want 302", got)
	}
	if got := l.TakeDropped("a"); got != 0 {
		t.Fatalf("second TakeDropped = %d, want 0", got)
	}
}

func TestLimiterPerApp(t *testing.T) {
	now := time.Unix(1000, 0)
	l := NewLimiter(1, 3, func() time.Time { return now })
	for i := 0; i < 3; i++ {
		l.Allow("a")
	}
	if l.Allow("a") {
		t.Fatal("app a should be exhausted")
	}
	if !l.Allow("b") {
		t.Fatal("app b should be unaffected by app a")
	}
}

func TestLimiterSetRateKeepsDropped(t *testing.T) {
	now := time.Unix(1000, 0)
	l := NewLimiter(1, 1, func() time.Time { return now })
	l.Allow("a")
	l.Allow("a") // denied
	l.SetRate("a", 10, 5)

	now = now.Add(time.Second)
	allowed := 0
	for i := 0; i < 10; i++ {
		if l.Allow("a") {
			allowed++
		}
	}
	if allowed != 5 {
		t.Fatalf("after SetRate, allowed %d, want burst 5", allowed)
	}
	if got := l.TakeDropped("a"); got != 1+5 {
		t.Fatalf("TakeDropped = %d, want 6", got)
	}
}

func TestLimiterConcurrent(t *testing.T) {
	now := time.Unix(1000, 0)
	l := NewLimiter(1, 100, func() time.Time { return now })
	var wg sync.WaitGroup
	var mu sync.Mutex
	allowed := 0
	for g := 0; g < 20; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 50; i++ {
				if l.Allow("a") {
					mu.Lock()
					allowed++
					mu.Unlock()
				}
			}
		}()
	}
	wg.Wait()
	if allowed != 100 {
		t.Fatalf("concurrent allowed %d, want 100", allowed)
	}
	if got := l.TakeDropped("a"); got != 1000-100 {
		t.Fatalf("TakeDropped = %d, want 900", got)
	}
}
