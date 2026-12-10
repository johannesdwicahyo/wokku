package portguard

import (
	"errors"
	"strings"
	"testing"
)

const (
	dockerUser = "iptables -w 5 -C DOCKER-USER -p tcp -m conntrack --ctstate DNAT --ctorigdstport 20000:29999 -j DROP"
	output     = "iptables -w 5 -C OUTPUT -p tcp -m owner --uid-owner 61000 -m conntrack --ctstate DNAT --ctorigdstport 20000:29999 -j DROP"
)

type fake struct {
	calls []string
	fail  map[string]bool // full argv string -> error
	// failN: command -> remaining failures before succeeding (for -C/-D loops)
	succeedN map[string]int
}

func (f *fake) run(name string, args ...string) error {
	c := name + " " + strings.Join(args, " ")
	f.calls = append(f.calls, c)
	if n, ok := f.succeedN[c]; ok && n > 0 {
		f.succeedN[c]--
		return nil
	}
	if f.fail[c] {
		return errors.New("fail")
	}
	return nil
}

func (f *fake) has(c string) bool {
	for _, x := range f.calls {
		if x == c {
			return true
		}
	}
	return false
}

func TestApplyInsertsWhenMissing(t *testing.T) {
	f := &fake{fail: map[string]bool{dockerUser: true, output: true, "ip6tables -w 5 -S DOCKER-USER": true}}
	if err := Apply(f.run, true, 61000); err != nil {
		t.Fatal(err)
	}
	if !f.has("iptables -w 5 -I DOCKER-USER 1 -p tcp -m conntrack --ctstate DNAT --ctorigdstport 20000:29999 -j DROP") {
		t.Fatalf("no DOCKER-USER insert: %v", f.calls)
	}
	if !f.has("iptables -w 5 -I OUTPUT 1 -p tcp -m owner --uid-owner 61000 -m conntrack --ctstate DNAT --ctorigdstport 20000:29999 -j DROP") {
		t.Fatalf("no OUTPUT insert: %v", f.calls)
	}
}

func TestApplyIdempotentWhenPresent(t *testing.T) {
	f := &fake{}
	if err := Apply(f.run, true, 61000); err != nil {
		t.Fatal(err)
	}
	for _, c := range f.calls {
		if strings.Contains(c, " -I ") || strings.Contains(c, " -D ") {
			t.Fatalf("unexpected mutation: %s", c)
		}
	}
}

func TestApplyDisabledDeletesAll(t *testing.T) {
	f := &fake{succeedN: map[string]int{dockerUser: 2, output: 1}, fail: map[string]bool{}}
	if err := Apply(f.run, false, 61000); err != nil {
		t.Fatal(err)
	}
	del := 0
	for _, c := range f.calls {
		if strings.Contains(c, " -D ") {
			del++
		}
		if strings.Contains(c, " -I ") {
			t.Fatalf("insert while disabled: %s", c)
		}
	}
	if del < 3 {
		t.Fatalf("want 3 deletes (2 dup + 1), got %d: %v", del, f.calls)
	}
}

func TestApplySkipsWhenDockerUserMissing(t *testing.T) {
	f := &fake{fail: map[string]bool{"iptables -w 5 -S DOCKER-USER": true, dockerUser: true}}
	if err := Apply(f.run, true, 61000); err != nil {
		t.Fatal(err)
	}
	for _, c := range f.calls {
		if strings.Contains(c, "DOCKER-USER 1") || c == dockerUser {
			t.Fatalf("touched DOCKER-USER rule: %s", c)
		}
	}
}

func TestApplyIp6OnlyWhenChainExists(t *testing.T) {
	f := &fake{}
	_ = Apply(f.run, true, 61000)
	if !f.has(strings.Replace(dockerUser, "iptables", "ip6tables", 1)) {
		t.Fatalf("no ip6 check: %v", f.calls)
	}
	g := &fake{fail: map[string]bool{"ip6tables -w 5 -S DOCKER-USER": true}}
	_ = Apply(g.run, true, 61000)
	for _, c := range g.calls {
		if strings.HasPrefix(c, "ip6tables") && !strings.Contains(c, "-S") {
			t.Fatalf("ip6 rule touched without chain: %s", c)
		}
	}
}
