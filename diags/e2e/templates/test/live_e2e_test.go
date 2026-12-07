//go:build integration

package test

import (
	"fmt"
	"net/http"
	"testing"
)

// TestLiveServiceE2E is a starter integration test template matching the
// devops/diags/e2e normalized layout (`test/*_test.go` + `//go:build integration`).
func TestLiveServiceE2E(t *testing.T) {
	RequireLiveStack(t)

	binPath := BuildBinary(t, "myapp-e2e", "../cmd/myapp")
	httpURL := RequireEnv(t, "E2E_HTTP_URL")

	t.Run("cli_version_smoke", func(t *testing.T) {
		code, stdout, stderr := RunBinaryCLI(t, binPath, nil, "--version")
		if code != 0 {
			t.Fatalf("expected exit 0, got %d (stdout=%q stderr=%q)", code, stdout, stderr)
		}
	})

	t.Run("live_service_endpoint", func(t *testing.T) {
		addr, release := AllocateListenerPort(t)
		proc := StartBinaryServer(t, binPath, addr, nil, []string{
			"--listener", addr,
			"--upstream", httpURL,
		}, release)

		resp, err := HTTPClient().Get(fmt.Sprintf("http://%s/healthz", addr))
		if err != nil {
			t.Fatalf("GET /healthz failed: %v\nprocess logs:\n%s", err, proc.Logs())
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("expected 200 OK, got %d\nprocess logs:\n%s", resp.StatusCode, proc.Logs())
		}
	})

	t.Run("unhealthy_upstream_propagates_failure", func(t *testing.T) {
		addr, release := AllocateListenerPort(t)
		proc := StartBinaryServer(t, binPath, addr, nil, []string{
			"--listener", addr,
			"--upstream", httpURL + "/fail",
		}, release)

		resp, err := HTTPClient().Get(fmt.Sprintf("http://%s/healthz", addr))
		if err != nil {
			t.Fatalf("GET /healthz failed: %v\nprocess logs:\n%s", err, proc.Logs())
		}
		_ = resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			t.Fatalf("expected non-200 failure status when upstream fails, got %d", resp.StatusCode)
		}
	})
}
