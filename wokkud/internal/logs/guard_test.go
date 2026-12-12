package logs

import (
	"net"
	"net/netip"
	"strings"
	"testing"
)

func TestBlockedIP(t *testing.T) {
	extra := []netip.Addr{netip.MustParseAddr("203.0.113.7")}
	cases := map[string]bool{
		"127.0.0.1":          true,
		"10.1.2.3":           true,
		"172.16.0.1":         true,
		"192.168.1.1":        true,
		"100.64.0.1":         true,
		"169.254.169.254":    true,
		"fe80::1":            true,
		"fc00::1":            true,
		"::1":                true,
		"::":                 true,
		"0.0.0.0":            true,
		"0.1.2.3":            true,
		"224.0.0.1":          true,
		"ff02::1":            true,
		"::ffff:10.0.0.1":    true,
		"::ffff:127.0.0.1":   true,
		"203.0.113.7":        true, // extra (host / control-plane IP)
		"::ffff:203.0.113.7": true,
		"::7f00:1":           true, // IPv4-compatible ::127.0.0.1
		"::a00:1":            true, // IPv4-compatible ::10.0.0.1
		"2002:7f00:1::1":     true, // 6to4
		"2001:0:1::1":        true, // Teredo
		"240.0.0.1":          true,
		"255.255.255.255":    true,
		"198.18.0.1":         true,
		"198.19.255.1":       true,
		"fec0::1":            true, // site-local
		"64:ff9b::a00:1":     true, // NAT64
		"1.1.1.1":            false,
		"2001:4860::8888":    false, // 2001::/32 must not swallow 2001:4860::
		"2606:4700::1111":    false,
		"::ffff:1.1.1.1":     false,
	}
	for s, want := range cases {
		if got := BlockedIP(netip.MustParseAddr(s), extra); got != want {
			t.Errorf("BlockedIP(%s) = %v, want %v", s, got, want)
		}
	}
}

func TestGuardedDialerRejectsDialedIP(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	calls := 0
	d := GuardedDialer(func() []netip.Addr { calls++; return nil })
	// "localhost" resolves before Control runs, so the resolved IP is what's checked.
	_, port, _ := net.SplitHostPort(ln.Addr().String())
	for _, host := range []string{"127.0.0.1", "localhost"} {
		c, err := d.Dial("tcp", net.JoinHostPort(host, port))
		if err == nil {
			c.Close()
			t.Fatalf("dial %s: want blocked, got connection", host)
		}
		if !strings.Contains(err.Error(), "blocked") {
			t.Fatalf("dial %s: want blocked error, got %v", host, err)
		}
	}
	if calls == 0 {
		t.Fatal("extra func never consulted at dial time")
	}
}
