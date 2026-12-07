//go:build integration || stress

// Package test provides reusable stdlib-only Go scaffolding for Docker Compose
// E2E integration and stress suites orchestrated by devops/diags/e2e/run_tests.sh.
package test

import (
	"bytes"
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	defaultCLITimeout   = 30 * time.Second
	defaultStartTimeout = 10 * time.Second
	defaultHTTPTimeout  = 5 * time.Second
	defaultStopGrace    = 1500 * time.Millisecond
)

type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// BinaryProcess manages a background server subprocess started by StartBinaryServer.
// Unlike exposing a raw *exec.Cmd after launching an internal Wait goroutine,
// Wait and Stop are idempotent and safe under -race.
type BinaryProcess struct {
	cmd      *exec.Cmd
	logs     *lockedBuffer
	doneCh   chan struct{}
	waitOnce sync.Once
	waitErr  error
}

// PID returns the OS process ID of the started binary, or 0 if unavailable.
func (p *BinaryProcess) PID() int {
	if p == nil || p.cmd == nil || p.cmd.Process == nil {
		return 0
	}
	return p.cmd.Process.Pid
}

// Logs returns a race-safe snapshot of combined stdout and stderr collected so far.
func (p *BinaryProcess) Logs() string {
	if p == nil || p.logs == nil {
		return ""
	}
	return p.logs.String()
}

// Wait blocks until the subprocess exits and returns its completion error.
// Safe to call multiple times or concurrently with t.Cleanup.
func (p *BinaryProcess) Wait() error {
	if p == nil {
		return nil
	}
	<-p.doneCh
	return p.waitErr
}

// Stop attempts graceful interruption first and falls back to Kill after grace expires.
func (p *BinaryProcess) Stop(grace time.Duration) error {
	if p == nil || p.cmd == nil || p.cmd.Process == nil {
		return nil
	}
	select {
	case <-p.doneCh:
		return p.waitErr
	default:
	}

	_ = p.cmd.Process.Signal(os.Interrupt)
	select {
	case <-p.doneCh:
		return p.waitErr
	case <-time.After(grace):
		_ = p.cmd.Process.Kill()
		<-p.doneCh
		return p.waitErr
	}
}

func mergeEnv(extraEnv []string) []string {
	if len(extraEnv) == 0 {
		return nil
	}
	base := os.Environ()
	out := make([]string, 0, len(base)+len(extraEnv))
	index := make(map[string]int, len(base)+len(extraEnv))

	normalizeKey := func(k string) string {
		if runtime.GOOS == "windows" {
			return strings.ToUpper(k)
		}
		return k
	}

	addPair := func(pair string) {
		k, _, ok := strings.Cut(pair, "=")
		if !ok {
			return
		}
		nk := normalizeKey(k)
		if pos, exists := index[nk]; exists {
			out[pos] = pair
			return
		}
		index[nk] = len(out)
		out = append(out, pair)
	}

	for _, pair := range base {
		addPair(pair)
	}
	for _, pair := range extraEnv {
		addPair(pair)
	}
	return out
}

// RequireLiveStack skips the test when E2E_LIVE_STACK != "1" (i.e. when run
// outside run_tests.sh int without a live Docker Compose stack).
func RequireLiveStack(t *testing.T) {
	t.Helper()
	if os.Getenv("E2E_LIVE_STACK") != "1" {
		t.Skip("Skipping live container E2E test: run ./test/run_tests.sh int to start Docker Compose stack")
	}
}

// RequireEnv returns the value of an environment variable or fails the test if unset/empty.
func RequireEnv(t *testing.T, key string) string {
	t.Helper()
	val := os.Getenv(key)
	if val == "" {
		t.Fatalf("Required E2E environment variable %s is unset (ensure e2e_finalize_stack exports it)", key)
	}
	return val
}

// AllocateListenerPort atomically reserves an ephemeral loopback TCP port and returns
// both the host:port string and a release callback to invoke right before starting the server.
func AllocateListenerPort(t *testing.T) (addr string, release func()) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("Failed to allocate listener port: %v", err)
	}
	return ln.Addr().String(), func() { _ = ln.Close() }
}

// BuildBinary compiles pkg (e.g. "../cmd/<app>") once into a temporary directory
// and returns the executable path (with .exe suffix on Windows).
func BuildBinary(t *testing.T, name, pkg string) string {
	t.Helper()
	binName := name
	if runtime.GOOS == "windows" {
		binName += ".exe"
	}
	binPath := filepath.Join(t.TempDir(), binName)
	// #nosec G204 -- Controlled test binary build
	cmd := exec.Command("go", "build", "-o", binPath, pkg)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("Failed to build binary %s (%s): %v\n%s", name, pkg, err, string(out))
	}
	return binPath
}

// RunBinaryCLI executes a compiled binary in one-shot CLI mode with a bounded timeout
// and returns its exit code, stdout, and stderr.
func RunBinaryCLI(t *testing.T, binPath string, extraEnv []string, args ...string) (exitCode int, stdout, stderr string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), defaultCLITimeout)
	defer cancel()

	// #nosec G204 -- Controlled test subprocess execution
	cmd := exec.CommandContext(ctx, binPath, args...)
	if env := mergeEnv(extraEnv); env != nil {
		cmd.Env = env
	}
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf

	err := cmd.Run()
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		t.Fatalf("Command timed out after %s: %s %v\nstdout:\n%s\nstderr:\n%s",
			defaultCLITimeout, binPath, args, outBuf.String(), errBuf.String())
	}
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return exitErr.ExitCode(), outBuf.String(), errBuf.String()
		}
		t.Fatalf("Failed to run %s %v: %v (stderr=%s)", binPath, args, err, errBuf.String())
	}
	return 0, outBuf.String(), errBuf.String()
}

// StartBinaryServer launches a long-running service subprocess, waits until listenerAddr
// accepts TCP connections (failing immediately if the process exits early), and cleans it up on test exit.
func StartBinaryServer(t *testing.T, binPath, listenerAddr string, extraEnv, args []string, release ...func()) *BinaryProcess {
	t.Helper()
	for _, fn := range release {
		fn()
	}

	logs := &lockedBuffer{}
	// #nosec G204 -- Controlled test server subprocess
	cmd := exec.Command(binPath, args...)
	if env := mergeEnv(extraEnv); env != nil {
		cmd.Env = env
	}
	cmd.Stdout = logs
	cmd.Stderr = logs

	if err := cmd.Start(); err != nil {
		t.Fatalf("Failed to start %s %v: %v", binPath, args, err)
	}

	proc := &BinaryProcess{
		cmd:    cmd,
		logs:   logs,
		doneCh: make(chan struct{}),
	}
	go func() {
		proc.waitOnce.Do(func() {
			proc.waitErr = cmd.Wait()
			close(proc.doneCh)
		})
	}()

	t.Cleanup(func() {
		_ = proc.Stop(defaultStopGrace)
	})

	if listenerAddr != "" {
		deadline := time.Now().Add(defaultStartTimeout)
		for time.Now().Before(deadline) {
			select {
			case <-proc.doneCh:
				t.Fatalf("Process exited early before listening on %s (%v):\n%s",
					listenerAddr, proc.waitErr, proc.Logs())
			default:
			}
			conn, err := net.DialTimeout("tcp", listenerAddr, 100*time.Millisecond)
			if err == nil {
				_ = conn.Close()
				return proc
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatalf("Timed out waiting for %s to listen on %s:\n%s", binPath, listenerAddr, proc.Logs())
	} else {
		select {
		case <-proc.doneCh:
			t.Fatalf("Process exited immediately on startup (%v):\n%s", proc.waitErr, proc.Logs())
		case <-time.After(150 * time.Millisecond):
		}
	}
	return proc
}

// HTTPClient returns a client with a bounded timeout suited for local E2E checks.
func HTTPClient() *http.Client {
	return &http.Client{Timeout: defaultHTTPTimeout}
}

// MakeProtectedSecretFile writes a 0600 file in a directory that passes strict secret
// path validation on both Unix (0400/0600 permissions) and Windows (outside Temp/Public).
func MakeProtectedSecretFile(t *testing.T, name, content string) string {
	t.Helper()
	var dir string
	if runtime.GOOS == "windows" {
		var err error
		dir, err = os.MkdirTemp(".", ".tmp-e2e-sec-*")
		if err != nil {
			t.Fatalf("Create protected secret dir: %v", err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(dir) })
		dir, err = filepath.Abs(dir)
		if err != nil {
			t.Fatalf("Resolve protected secret dir: %v", err)
		}
	} else {
		dir = t.TempDir()
	}
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatalf("Write protected secret file %s: %v", p, err)
	}
	return p
}

// TCPAddress joins host and port cleanly for both IPv4 and IPv6 endpoints.
func TCPAddress(host, port string) string {
	return net.JoinHostPort(host, port)
}
