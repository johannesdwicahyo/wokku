package logs

import (
	"fmt"
	"net"
	"net/netip"
	"syscall"
	"time"
)

// Ranges the netip predicates don't cover. Loopback, RFC 1918, ULA,
// link-local, multicast and unspecified are checked via netip methods.
var blockedPrefixes = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),     // "this network"
	netip.MustParsePrefix("100.64.0.0/10"), // CGNAT
	netip.MustParsePrefix("198.18.0.0/15"), // benchmarking
	netip.MustParsePrefix("240.0.0.0/4"),   // reserved, incl. broadcast
	netip.MustParsePrefix("::/96"),         // IPv4-compatible ::a.b.c.d (Unmap only handles ::ffff:)
	netip.MustParsePrefix("64:ff9b::/96"),  // NAT64: could translate to a private IPv4
	netip.MustParsePrefix("2001::/32"),     // Teredo: embeds an IPv4
	netip.MustParsePrefix("2002::/16"),     // 6to4: embeds an IPv4
	netip.MustParsePrefix("fec0::/10"),     // deprecated site-local
}

// BlockedIP reports whether a drain may not connect to ip: anything internal,
// plus extra (the host's own and the control plane's addresses).
func BlockedIP(ip netip.Addr, extra []netip.Addr) bool {
	ip = ip.Unmap().WithZone("")
	if !ip.IsValid() || ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
		ip.IsMulticast() || ip.IsUnspecified() {
		return true
	}
	for _, p := range blockedPrefixes {
		if p.Contains(ip) {
			return true
		}
	}
	for _, e := range extra {
		if e.Unmap().WithZone("") == ip {
			return true
		}
	}
	return false
}

// GuardedDialer returns a dialer that refuses blocked addresses. Control runs
// per connection attempt on the resolved IP, which defeats DNS rebinding.
// extra is called at dial time.
func GuardedDialer(extra func() []netip.Addr) *net.Dialer {
	return &net.Dialer{
		Timeout: 10 * time.Second,
		Control: func(_, address string, _ syscall.RawConn) error {
			ap, err := netip.ParseAddrPort(address)
			if err != nil {
				return fmt.Errorf("blocked destination %q: %v", address, err)
			}
			var ex []netip.Addr
			if extra != nil {
				ex = extra()
			}
			if BlockedIP(ap.Addr(), ex) {
				return fmt.Errorf("blocked destination address %s", ap.Addr())
			}
			return nil
		},
	}
}
