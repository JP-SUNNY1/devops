// Command server runs the DevOps task web service.
//
// Usage:
//
//	server               start the HTTP server (configured via environment variables)
//	server healthcheck   probe the local /health endpoint and exit 0 or 1
//
// The healthcheck subcommand exists because the production image is
// distroless: it has no shell, curl or wget, so the binary checks itself.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/jp-sunny1/devops/apps/go/internal/config"
	"github.com/jp-sunny1/devops/apps/go/internal/server"
	"github.com/jp-sunny1/devops/apps/go/internal/tracing"
	"github.com/jp-sunny1/devops/apps/go/internal/version"
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		if err := healthcheck(os.Getenv); err != nil {
			fmt.Fprintln(os.Stderr, "healthcheck failed:", err)
			os.Exit(1)
		}
		return
	}

	// SIGTERM is what Docker, Kubernetes and systemd send to stop a process;
	// SIGINT is Ctrl+C. Either one cancels ctx and starts a graceful shutdown.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	if err := run(ctx, os.Getenv, os.Stdout, nil); err != nil {
		fmt.Fprintln(os.Stderr, "fatal:", err)
		os.Exit(1)
	}
}

// run starts the server and blocks until ctx is cancelled or the listener
// fails. If ready is non-nil it receives the bound address once the server
// accepts connections (used by tests, which listen on a random port).
func run(ctx context.Context, getenv func(string) string, stdout io.Writer, ready chan<- string) error {
	cfg, err := config.Load(getenv)
	if err != nil {
		return fmt.Errorf("invalid configuration: %w", err)
	}

	// One JSON object per line on stdout: the container runtime captures it
	// and the log pipeline can parse fields without regular expressions.
	logger := slog.New(slog.NewJSONHandler(stdout, &slog.HandlerOptions{Level: cfg.LogLevel})).With(
		"service", "devops-task",
		"environment", cfg.Environment,
		"version", version.Version,
	)

	shutdownTracing, err := tracing.Setup(ctx, cfg.TracingEndpoint, tracing.Service{
		Name:        "devops-task",
		Version:     version.Version,
		Environment: cfg.Environment,
	}, logger)
	if err != nil {
		return fmt.Errorf("tracing: %w", err)
	}
	// Runs after the HTTP server has drained: the spans of the last requests
	// are sent before the process exits. A trace backend that is down costs
	// at most these few seconds.
	defer func() {
		flushCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if err := shutdownTracing(flushCtx); err != nil {
			logger.Warn("tracing shutdown", "error", err.Error())
		}
	}()

	app := server.New(cfg, logger)
	httpServer := &http.Server{
		Handler: app.Handler(),
		// Timeouts stop slow or stalled clients from holding connections open
		// forever (the default is no timeout at all).
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      15 * time.Second,
		IdleTimeout:       60 * time.Second,
		ErrorLog:          slog.NewLogLogger(logger.Handler(), slog.LevelWarn),
	}

	listener, err := (&net.ListenConfig{}).Listen(ctx, "tcp", net.JoinHostPort("", strconv.Itoa(cfg.Port)))
	if err != nil {
		return fmt.Errorf("listen on port %d: %w", cfg.Port, err)
	}

	serveErr := make(chan error, 1)
	go func() { serveErr <- httpServer.Serve(listener) }()

	logger.Info("server started",
		"addr", listener.Addr().String(),
		"commit", version.Commit,
		"log_level", cfg.LogLevel.String(),
		"debug_endpoint_enabled", cfg.DebugToken != "",
		"tracing_enabled", cfg.TracingEndpoint != "",
	)
	if ready != nil {
		ready <- listener.Addr().String()
	}

	select {
	case err := <-serveErr:
		return fmt.Errorf("http server stopped unexpectedly: %w", err)
	case <-ctx.Done():
	}

	// Graceful shutdown: fail the health check first so new traffic is routed
	// elsewhere, then stop accepting connections and wait for in-flight
	// requests, but never longer than the configured timeout.
	logger.Info("shutdown signal received, draining", "timeout", cfg.ShutdownTimeout.String())
	app.SetDraining()

	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer cancel()
	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("graceful shutdown did not finish within %s: %w", cfg.ShutdownTimeout, err)
	}
	if err := <-serveErr; err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	logger.Info("server stopped cleanly")
	return nil
}

// healthcheck performs GET /health against this container's own port.
func healthcheck(getenv func(string) string) error {
	cfg, err := config.Load(getenv)
	if err != nil {
		return err
	}
	// One request, one connection: keep-alives are pointless for a probe and
	// would leave an idle connection behind for the server to clean up.
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	url := "http://" + net.JoinHostPort("127.0.0.1", strconv.Itoa(cfg.Port)) + "/health"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	// The body is drained and closed so the connection shuts down cleanly;
	// a failure to close it changes nothing about the probe's answer.
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, resp.Body)
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("unexpected status %d", resp.StatusCode)
	}
	return nil
}
