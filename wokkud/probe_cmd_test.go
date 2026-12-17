package main

import (
	"testing"

	"github.com/docker/docker/api/types/swarm"
)

func TestFormatReport(t *testing.T) {
	got := formatReport([]reportRow{{"b", false, "no answer on port 80 (timeout)"}, {"a", true, ""}})
	want := "a\tok\t\nb\tFAIL\tno answer on port 80 (timeout)\n"
	if got != want {
		t.Fatalf("got %q", got)
	}
}

func TestTargetPort(t *testing.T) {
	s := swarm.Service{}
	if targetPort(s) != 0 {
		t.Fatal("want 0")
	}
	s.Endpoint.Spec.Ports = []swarm.PortConfig{{Protocol: swarm.PortConfigProtocolUDP, TargetPort: 1}, {Protocol: swarm.PortConfigProtocolTCP, TargetPort: 3000}}
	if targetPort(s) != 3000 {
		t.Fatal("want 3000")
	}
}
