// Package portguard keeps two iptables rules present so containers and build
// steps cannot dial the Swarm published ports (20000-29999) through DNAT.
// It only ever -C/-I/-D's its own two rules; other rules are never touched.
package portguard

import (
	"errors"
	"fmt"
	"log"
	"os/exec"
	"strings"
	"sync/atomic"
)

// Runner runs a command and returns its error (nil = exit 0).
type Runner func(name string, args ...string) error

// ExecRunner is the real Runner.
func ExecRunner(name string, args ...string) error {
	return exec.Command(name, args...).Run()
}

const (
	dnat       = "-m conntrack --ctstate DNAT --ctorigdstport 20000:29999 -j DROP"
	maxDeletes = 10
)

// absent reports whether err is iptables' "rule not present" (exit 1); any
// other failure (lock timeout = 4, etc.) must not be read as absence.
func absent(err error) bool {
	var ee interface{ ExitCode() int }
	return errors.As(err, &ee) && ee.ExitCode() == 1
}

var loggedMissing atomic.Bool

type rule struct {
	bin, chain, spec string
}

// Apply ensures (enabled) or removes (!enabled) the guard rules.
func Apply(run Runner, enabled bool, builderUID int) error {
	var rules []rule
	if err := run("iptables", "-w", "5", "-S", "DOCKER-USER"); err != nil {
		if !loggedMissing.Swap(true) {
			log.Printf("wokkud: portguard: DOCKER-USER chain missing, skipping that rule")
		}
	} else {
		spec := "-p tcp " + dnat
		rules = append(rules, rule{"iptables", "DOCKER-USER", spec})
		if run("ip6tables", "-w", "5", "-S", "DOCKER-USER") == nil {
			rules = append(rules, rule{"ip6tables", "DOCKER-USER", spec})
		}
	}
	rules = append(rules, rule{"iptables", "OUTPUT", fmt.Sprintf("-p tcp -m owner --uid-owner %d %s", builderUID, dnat)})

	var errs []string
	for _, r := range rules {
		spec := strings.Fields(r.spec)
		argv := func(op string, extra ...string) []string {
			a := append([]string{"-w", "5", op, r.chain}, extra...)
			return append(a, spec...)
		}
		if enabled {
			cerr := run(r.bin, argv("-C")...)
			if cerr == nil {
				continue
			}
			if !absent(cerr) {
				errs = append(errs, fmt.Sprintf("%s check %s: %v", r.bin, r.chain, cerr))
				continue
			}
			if err := run(r.bin, argv("-I", "1")...); err != nil {
				errs = append(errs, fmt.Sprintf("%s insert %s: %v", r.bin, r.chain, err))
				continue
			}
			log.Printf("wokkud: portguard: inserted %s rule in %s", r.bin, r.chain)
			continue
		}
		for i := 0; i < maxDeletes; i++ {
			cerr := run(r.bin, argv("-C")...)
			if cerr != nil {
				if !absent(cerr) {
					errs = append(errs, fmt.Sprintf("%s check %s: %v", r.bin, r.chain, cerr))
				}
				break
			}
			if err := run(r.bin, argv("-D")...); err != nil {
				errs = append(errs, fmt.Sprintf("%s delete %s: %v", r.bin, r.chain, err))
				break
			}
			log.Printf("wokkud: portguard: deleted %s rule from %s", r.bin, r.chain)
		}
	}
	if len(errs) > 0 {
		return fmt.Errorf("portguard: %s", strings.Join(errs, "; "))
	}
	return nil
}
