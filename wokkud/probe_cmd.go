// `wokkud probe` (the in-container checker) and `wokkud probe-report` (founder
// diagnostic: runs the probe inside each running web container's netns).
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/docker/docker/api/types/filters"
	"github.com/docker/docker/api/types/swarm"
	"github.com/docker/docker/client"

	"wokku.cloud/wokkud/internal/probe"
)

func probeMain() int {
	fs := flag.NewFlagSet("probe", flag.ContinueOnError)
	port := fs.Int("port", 0, "port")
	mode := fs.String("mode", "auto", "auto|path")
	path := fs.String("path", "/", "path (mode path)")
	host := fs.String("host", "", "Host header")
	if err := fs.Parse(os.Args[2:]); err != nil {
		return 1
	}
	ok, line := probe.Check(context.Background(), probe.Opts{Port: *port, Mode: *mode, Path: *path, Host: *host})
	if !ok {
		fmt.Println(line)
		return 1
	}
	return 0
}

type reportRow struct {
	App  string
	OK   bool
	Line string
}

func (r reportRow) String() string {
	st := "ok"
	if !r.OK {
		st = "FAIL"
	}
	return r.App + "\t" + st + "\t" + r.Line
}

// formatReport sorts rows by app so output is stable.
func formatReport(rows []reportRow) string {
	sort.Slice(rows, func(i, j int) bool { return rows[i].App < rows[j].App })
	var b strings.Builder
	for _, r := range rows {
		b.WriteString(r.String() + "\n")
	}
	return b.String()
}

// targetPort is the first TCP target port the service publishes, or 0.
func targetPort(s swarm.Service) int {
	for _, p := range s.Endpoint.Spec.Ports {
		if p.Protocol == swarm.PortConfigProtocolTCP && p.TargetPort != 0 {
			return int(p.TargetPort)
		}
	}
	return 0
}

func probeReportMain() int {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	cli, err := client.NewClientWithOpts(client.FromEnv, client.WithAPIVersionNegotiation())
	if err != nil {
		fmt.Fprintln(os.Stderr, "wokkud probe-report:", err)
		return 1
	}
	f := filters.NewArgs(filters.Arg("label", "wokku.managed=true"), filters.Arg("label", "wokku.process=web"))
	svcs, err := cli.ServiceList(ctx, swarm.ServiceListOptions{Filters: f})
	if err != nil {
		fmt.Fprintln(os.Stderr, "wokkud probe-report:", err)
		return 1
	}
	var rows []reportRow
	for _, s := range svcs {
		app, port := s.Spec.Labels["wokku.app"], targetPort(s)
		if port == 0 {
			continue
		}
		tf := filters.NewArgs(filters.Arg("service", s.ID), filters.Arg("desired-state", "running"))
		tasks, err := cli.TaskList(ctx, swarm.TaskListOptions{Filters: tf})
		if err != nil {
			continue
		}
		for _, t := range tasks {
			if t.Status.State != swarm.TaskStateRunning || t.Status.ContainerStatus == nil {
				continue
			}
			c, err := cli.ContainerInspect(ctx, t.Status.ContainerStatus.ContainerID)
			if err != nil || c.State == nil || c.State.Pid == 0 {
				continue
			}
			// No wokku.domain label on the service: app name stands in as Host.
			out, err := exec.CommandContext(ctx, "nsenter", "-t", strconv.Itoa(c.State.Pid), "-n",
				probe.Dir+"/wokku-probe", "probe", "--port", strconv.Itoa(port), "--mode", "auto", "--host", app).CombinedOutput()
			rows = append(rows, reportRow{App: app, OK: err == nil, Line: strings.TrimSpace(string(out))})
		}
	}
	fmt.Print(formatReport(rows))
	return 0
}
