//go:build stress

package test

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// TestStressTemplate demonstrates a starter concurrency stress test run under
// `run_tests.sh stress` (`-tags=stress`) separate from unit and Compose E2E runs.
// Worker goroutines never call t.Fatal directly; errors are aggregated safely.
func TestStressTemplate(t *testing.T) {
	const (
		workers    = 32
		iterations = 100
	)

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	var errCount atomic.Int64
	var wg sync.WaitGroup
	wg.Add(workers)
	for range workers {
		go func() {
			defer wg.Done()
			for range iterations {
				if ctx.Err() != nil {
					errCount.Add(1)
					return
				}
				// Execute target operation with ctx and increment errCount on unexpected failure.
			}
		}()
	}
	wg.Wait()

	if n := errCount.Load(); n > 0 {
		t.Fatalf("stress run encountered %d errors", n)
	}
}
