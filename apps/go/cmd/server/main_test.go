package main

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"
)

// syncBuffer lets the server goroutine write logs while the test reads them.
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func envWithPort(port string) func(string) string {
	return func(k string) string {
		if k == "PORT" {
			return port
		}
		return ""
	}
}

func freePort(t *testing.T) string {
	t.Helper()
	l, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("cannot find a free port: %v", err)
	}
	defer func() { _ = l.Close() }()
	_, port, _ := net.SplitHostPort(l.Addr().String())
	return port
}

// The service must serve requests, then exit cleanly (nil error) when the
// context is cancelled, which is what SIGTERM does in main().
func TestRunServesAndShutsDownGracefully(t *testing.T) {
	port := freePort(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	logs := &syncBuffer{}
	ready := make(chan string, 1)
	done := make(chan error, 1)
	go func() { done <- run(ctx, envWithPort(port), logs, ready) }()

	select {
	case <-ready:
	case err := <-done:
		t.Fatalf("run() exited before becoming ready: %v", err)
	case <-time.After(5 * time.Second):
		t.Fatal("server did not become ready within 5s")
	}

	// Keep-alives are disabled so the test leaves no idle or half-open
	// connection behind: http.Server.Shutdown waits up to 5s for connections
	// that were opened but never used, which would make this test flaky.
	client := &http.Client{Timeout: 2 * time.Second, Transport: &http.Transport{DisableKeepAlives: true}}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://127.0.0.1:"+port+"/health", nil)
	if err != nil {
		t.Fatalf("build request: %v", err)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("GET /health: %v", err)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /health status = %d, want 200", resp.StatusCode)
	}

	if err := healthcheck(envWithPort(port)); err != nil {
		t.Errorf("healthcheck against a running server failed: %v", err)
	}

	cancel() // equivalent to receiving SIGTERM

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("run() returned %v after shutdown, want nil", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("server did not shut down within 5s; logs:\n%s", logs.String())
	}

	out := logs.String()
	for _, want := range []string{`"msg":"server started"`, `"msg":"shutdown signal received, draining"`, `"msg":"server stopped cleanly"`} {
		if !strings.Contains(out, want) {
			t.Errorf("logs are missing %s\n%s", want, out)
		}
	}
}

func TestRunRejectsInvalidConfiguration(t *testing.T) {
	err := run(context.Background(), envWithPort("not-a-port"), &syncBuffer{}, nil)
	if err == nil || !strings.Contains(err.Error(), "invalid configuration") {
		t.Fatalf("run() error = %v, want an invalid configuration error", err)
	}
}

func TestHealthcheckFailsWhenNothingIsListening(t *testing.T) {
	if err := healthcheck(envWithPort(freePort(t))); err == nil {
		t.Fatal("healthcheck returned nil against a closed port, want an error")
	}
}
