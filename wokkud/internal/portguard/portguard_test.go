package portguard

import (
	"errors"
	"strings"
	"testing"
)

const (
	tDNAT   = "-m conntrack --ctstate DNAT --ctorigdstport 20000:29999 -j DROP"
	duSpec  = "DOCKER-USER -p tcp " + tDNAT
	outSpec = "OUTPUT -p tcp -m owner --uid-owner 61000 " + tDNAT
)

type exitErr int

func (e exitErr) Error() string { return "exit" }
func (e exitErr) ExitCode() int { return int(e) }

// fake models iptables state: present[rule key] = copies installed.
type fake struct {
	calls   []string
	present map[string]int
	always  bool            // -C always succeeds, -D never removes
	chainNo map[string]bool // "iptables"/"ip6tables" -> DOCKER-USER chain missing
	checkRC int             // exit code for absent -C (default 1)
}

func (f *fake) run(name string, args ...string) error {
	f.calls = append(f.calls, name+" "+strings.Join(args, " "))
	if args[2] == "-S" {
		if f.chainNo[name] {
			return exitErr(1)
		}
		return nil
	}
	return f.apply(name, args[2], args)
}

func (f *fake) apply(name, op string, args []string) error {
	var key string
	switch op {
	case "-I":
		key = name + " " + args[3] + " " + strings.Join(args[5:], " ")
		f.present[key]++
		return nil
	default:
		key = name + " " + args[3] + " " + strings.Join(args[4:], " ")
	}
	switch op {
	case "-C":
		if f.always || f.present[key] > 0 {
			return nil
		}
		rc := f.checkRC
		if rc == 0 {
			rc = 1
		}
		return exitErr(rc)
	case "-D":
		if !f.always && f.present[key] > 0 {
			f.present[key]--
		}
		return nil
	}
	return errors.New("unexpected op " + op)
}

func count(f *fake, prefix string) (n int) {
	for _, c := range f.calls {
		if strings.HasPrefix(c, prefix) {
			n++
		}
	}
	return
}

func newFake() *fake { return &fake{present: map[string]int{}, chainNo: map[string]bool{}} }

func TestApplyInsertsWhenMissing(t *testing.T) {
	f := newFake()
	f.chainNo["ip6tables"] = true
	if err := Apply(f.run, true, 61000); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"iptables -w 5 -I DOCKER-USER 1 -p tcp " + tDNAT,
		"iptables -w 5 -I OUTPUT 1 -p tcp -m owner --uid-owner 61000 " + tDNAT,
	} {
		if count(f, want) != 1 {
			t.Fatalf("want one %q in %v", want, f.calls)
		}
	}
}

func TestApplyIdempotentWhenPresent(t *testing.T) {
	f := newFake()
	f.always = true
	if err := Apply(f.run, true, 61000); err != nil {
		t.Fatal(err)
	}
	if count(f, "iptables -w 5 -I") != 0 || count(f, "ip6tables -w 5 -I") != 0 {
		t.Fatalf("unexpected insert: %v", f.calls)
	}
}

func TestApplyLockErrorDoesNotInsert(t *testing.T) {
	f := newFake()
	f.checkRC = 4
	if err := Apply(f.run, true, 61000); err == nil {
		t.Fatal("want error on exit 4")
	}
	if count(f, "iptables -w 5 -I") != 0 || count(f, "ip6tables -w 5 -I") != 0 {
		t.Fatalf("inserted despite lock error: %v", f.calls)
	}
}

func TestApplyDisabledDeletesAll(t *testing.T) {
	f := newFake()
	f.chainNo["ip6tables"] = true
	f.present["iptables DOCKER-USER -p tcp "+tDNAT] = 1
	f.present["iptables OUTPUT -p tcp -m owner --uid-owner 61000 "+tDNAT] = 1
	if err := Apply(f.run, false, 61000); err != nil {
		t.Fatal(err)
	}
	if n := count(f, "iptables -w 5 -D DOCKER-USER -p tcp "+tDNAT); n != 1 {
		t.Fatalf("DOCKER-USER deletes = %d: %v", n, f.calls)
	}
	if n := count(f, "iptables -w 5 -D OUTPUT -p tcp -m owner --uid-owner 61000 "+tDNAT); n != 1 {
		t.Fatalf("OUTPUT deletes = %d: %v", n, f.calls)
	}
	if count(f, "iptables -w 5 -I") != 0 {
		t.Fatalf("insert while disabled: %v", f.calls)
	}
}

func TestApplyDisabledCapsDeletions(t *testing.T) {
	f := newFake()
	f.always = true
	f.chainNo["ip6tables"] = true
	if err := Apply(f.run, false, 61000); err != nil {
		t.Fatal(err)
	}
	if n := count(f, "iptables -w 5 -D DOCKER-USER "); n != 10 {
		t.Fatalf("DOCKER-USER deletes = %d", n)
	}
	if n := count(f, "iptables -w 5 -D OUTPUT "); n != 10 {
		t.Fatalf("OUTPUT deletes = %d", n)
	}
}

func TestApplySkipsWhenDockerUserMissing(t *testing.T) {
	f := newFake()
	f.chainNo["iptables"] = true
	if err := Apply(f.run, true, 61000); err != nil {
		t.Fatal(err)
	}
	if count(f, "iptables -w 5 -C DOCKER-USER")+count(f, "iptables -w 5 -I DOCKER-USER") != 0 {
		t.Fatalf("touched DOCKER-USER: %v", f.calls)
	}
}

func TestApplyIp6OnlyWhenChainExists(t *testing.T) {
	f := newFake()
	_ = Apply(f.run, true, 61000)
	if count(f, "ip6tables -w 5 -C DOCKER-USER") != 1 {
		t.Fatalf("no ip6 check: %v", f.calls)
	}
	g := newFake()
	g.chainNo["ip6tables"] = true
	_ = Apply(g.run, true, 61000)
	if count(g, "ip6tables -w 5 -C") != 0 {
		t.Fatalf("ip6 rule touched without chain: %v", g.calls)
	}
}
