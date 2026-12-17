// Package probe is the static, shell-free HTTP checker mounted read-only into
// every web container (/.wokku/wokku-probe) as a Docker exec-form health check,
// and also run from the host inside a container's netns by `probe-report`.
package probe

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Dir is where wokkud installs its own binary as wokku-probe.
const Dir = "/var/lib/wokkud/probe"

// timeout stays under Docker's 10 s health-check timeout; a var so tests can shrink it.
var timeout = 8 * time.Second

type Opts struct {
	Port int
	Mode string // "auto" | "path"
	Path string
	Host string
}

// Check returns ok and, on failure, the single-line cause. Never prints bodies or headers.
func Check(ctx context.Context, o Opts) (bool, string) {
	path := "/"
	if o.Mode == "path" {
		path = o.Path
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, fmt.Sprintf("http://127.0.0.1:%d%s", o.Port, path), nil)
	if err != nil {
		return false, fmt.Sprintf("no answer on port %d (%s)", o.Port, shortCause(err))
	}
	if o.Host != "" {
		req.Host = o.Host
	}
	req.Header.Set("X-Forwarded-Proto", "https")
	req.Header.Set("User-Agent", "wokku-health")
	c := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := c.Do(req)
	if err != nil {
		return false, fmt.Sprintf("no answer on port %d (%s)", o.Port, shortCause(err))
	}
	io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<16))
	resp.Body.Close()
	if o.Mode == "path" && (resp.StatusCode < 200 || resp.StatusCode >= 400) {
		return false, fmt.Sprintf("GET %s returned %d", path, resp.StatusCode)
	}
	return true, ""
}

// InNetns runs the host's wokku-probe inside the network namespace of process
// pid (a container's init) via nsenter. A probe that ran and failed is
// (false, line, nil); err means the probe could not be run at all.
func InNetns(ctx context.Context, pid int, o Opts) (bool, string, error) {
	out, err := exec.CommandContext(ctx, "nsenter", netnsArgs(pid, o)...).CombinedOutput()
	return classify(string(out), err, ctx.Err())
}

// probeLine matches exactly the one-line failures Check prints.
var probeLine = regexp.MustCompile(`^(no answer on port \d+ \(.+\)|GET \S+ returned \d{3})$`)

// classify reads an nsenter+probe run. Only a recognised probe line counts as
// "the app failed the probe"; nsenter's own errors (pid gone, binary missing,
// usage text) and timeouts are errors — the caller must not judge on them.
func classify(out string, err, ctxErr error) (bool, string, error) {
	line := strings.TrimSpace(out)
	if ctxErr != nil {
		return false, "", ctxErr
	}
	if err == nil {
		return true, "", nil
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) && ee.ExitCode() == 1 && probeLine.MatchString(line) {
		return false, line, nil
	}
	return false, "", fmt.Errorf("probe did not run: %v: %.200s", err, line)
}

func netnsArgs(pid int, o Opts) []string {
	args := []string{"-t", strconv.Itoa(pid), "-n", filepath.Join(Dir, "wokku-probe"), "probe",
		"--port", strconv.Itoa(o.Port), "--mode", o.Mode}
	if o.Mode == "path" {
		args = append(args, "--path", o.Path)
	}
	if o.Host != "" {
		args = append(args, "--host", o.Host)
	}
	return args
}

func shortCause(err error) string {
	var ne net.Error
	switch {
	case errors.Is(err, syscall.ECONNREFUSED):
		return "connection refused"
	case errors.Is(err, syscall.ECONNRESET):
		return "connection reset"
	case errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &ne) && ne.Timeout()):
		return "timeout"
	}
	s := err.Error()
	if i := strings.LastIndex(s, ": "); i >= 0 {
		s = s[i+2:]
	}
	if len(s) > 80 {
		s = s[:80]
	}
	return s
}

// Install atomically copies selfPath to dir/wokku-probe (0755).
func Install(selfPath, dir string) error {
	src, err := os.Open(selfPath)
	if err != nil {
		return err
	}
	defer src.Close()
	tmp := filepath.Join(dir, "wokku-probe.tmp")
	dst, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	if _, err := io.Copy(dst, src); err != nil {
		dst.Close()
		return err
	}
	if err := dst.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmp, 0o755); err != nil {
		return err
	}
	return os.Rename(tmp, filepath.Join(dir, "wokku-probe"))
}
