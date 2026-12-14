package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"go.opentelemetry.io/otel"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/sdk/trace/tracetest"
	"go.opentelemetry.io/otel/trace/noop"

	"github.com/jp-sunny1/devops/apps/go/internal/config"
	"github.com/jp-sunny1/devops/apps/go/internal/version"
)

// newTestServer returns a server plus the buffer its JSON logs are written to.
func newTestServer(t *testing.T, cfg config.Config) (*Server, *bytes.Buffer) {
	t.Helper()
	logs := &bytes.Buffer{}
	logger := slog.New(slog.NewJSONHandler(logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	return New(cfg, logger), logs
}

func do(t *testing.T, s *Server, method, target string, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequestWithContext(context.Background(), method, target, nil)
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	s.Handler().ServeHTTP(rec, req)
	return rec
}

func scrape(t *testing.T, s *Server) string {
	t.Helper()
	rec := do(t, s, http.MethodGet, "/metrics", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /metrics status = %d, want 200", rec.Code)
	}
	body, _ := io.ReadAll(rec.Body)
	return string(body)
}

func TestRootReturnsMessageStatusAndVersion(t *testing.T) {
	s, _ := newTestServer(t, config.Config{Environment: "test"})
	rec := do(t, s, http.MethodGet, "/", nil)

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("Content-Type = %q, want application/json", ct)
	}
	var got map[string]string
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("body is not JSON: %v (%s)", err, rec.Body.String())
	}
	want := map[string]string{
		"message": "Hello from DevOps Task!",
		"status":  "running",
		"version": version.Version,
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("body[%q] = %q, want %q", k, got[k], v)
		}
	}
}

func TestHealthIsOKWhileServing(t *testing.T) {
	s, _ := newTestServer(t, config.Config{})
	rec := do(t, s, http.MethodGet, "/health", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}
	if !strings.Contains(rec.Body.String(), `"status":"ok"`) {
		t.Errorf("body = %s, want status ok", rec.Body.String())
	}
}

// Once shutdown starts the health check must fail, so load balancers and
// Kubernetes stop sending new traffic while in-flight requests finish.
func TestHealthFailsWhileDraining(t *testing.T) {
	s, _ := newTestServer(t, config.Config{})
	s.SetDraining()
	rec := do(t, s, http.MethodGet, "/health", nil)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", rec.Code)
	}
}

func TestMetricsExposeRequestErrorAndLatencySeries(t *testing.T) {
	s, _ := newTestServer(t, config.Config{DebugToken: "tok"})
	do(t, s, http.MethodGet, "/", nil)
	do(t, s, http.MethodGet, "/", nil)
	do(t, s, http.MethodGet, "/debug/fail", map[string]string{"X-Debug-Token": "tok"})

	body := scrape(t, s)
	for _, want := range []string{
		`http_requests_total{method="GET",path="/",status="200"} 2`,
		`http_requests_total{method="GET",path="/debug/fail",status="500"} 1`,
		`http_request_errors_total{method="GET",path="/debug/fail",status="500"} 1`,
		`http_request_duration_seconds_bucket{method="GET",path="/",le="+Inf"} 2`,
		`http_request_duration_seconds_count{method="GET",path="/"} 2`,
		`app_info{environment="",version="` + version.Version + `"} 1`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("metrics output is missing %q", want)
		}
	}
}

// Probes and scrapes would drown real traffic in the dashboards, so they are
// deliberately left out of the request metrics.
func TestHealthAndMetricsAreNotCountedAsTraffic(t *testing.T) {
	s, _ := newTestServer(t, config.Config{})
	do(t, s, http.MethodGet, "/health", nil)
	scrape(t, s) // the first scrape is itself a request that must not be counted
	body := scrape(t, s)
	if strings.Contains(body, `path="/health"`) || strings.Contains(body, `path="/metrics"`) {
		t.Errorf("health/metrics requests must not appear in http_requests_total:\n%s", body)
	}
}

// Unknown URLs share one label value; otherwise a scanner hitting random
// paths would create an unbounded number of time series.
func TestUnknownPathsShareOneLabelValue(t *testing.T) {
	s, _ := newTestServer(t, config.Config{})
	for _, p := range []string{"/nope", "/wp-login.php", "/a/b/c"} {
		if rec := do(t, s, http.MethodGet, p, nil); rec.Code != http.StatusNotFound {
			t.Fatalf("GET %s status = %d, want 404", p, rec.Code)
		}
	}
	body := scrape(t, s)
	if !strings.Contains(body, `http_requests_total{method="GET",path="unmatched",status="404"} 3`) {
		t.Errorf("want the three 404s under path=\"unmatched\", got:\n%s", body)
	}
	if strings.Contains(body, "wp-login") {
		t.Error("raw request path leaked into a metric label")
	}
}

func TestWrongMethodIsRejected(t *testing.T) {
	s, _ := newTestServer(t, config.Config{})
	if rec := do(t, s, http.MethodPost, "/", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST / status = %d, want 405", rec.Code)
	}
}

func TestDebugFailEndpoint(t *testing.T) {
	t.Run("disabled when no token is configured", func(t *testing.T) {
		s, _ := newTestServer(t, config.Config{})
		rec := do(t, s, http.MethodGet, "/debug/fail", map[string]string{"X-Debug-Token": ""})
		if rec.Code != http.StatusNotFound {
			t.Errorf("status = %d, want 404", rec.Code)
		}
	})
	t.Run("rejects a wrong token", func(t *testing.T) {
		s, _ := newTestServer(t, config.Config{DebugToken: "right"})
		rec := do(t, s, http.MethodGet, "/debug/fail", map[string]string{"X-Debug-Token": "wrong"})
		if rec.Code != http.StatusForbidden {
			t.Errorf("status = %d, want 403", rec.Code)
		}
	})
	t.Run("returns 500 and logs an error with the right token", func(t *testing.T) {
		s, logs := newTestServer(t, config.Config{DebugToken: "right"})
		rec := do(t, s, http.MethodGet, "/debug/fail", map[string]string{"X-Debug-Token": "right"})
		if rec.Code != http.StatusInternalServerError {
			t.Errorf("status = %d, want 500", rec.Code)
		}
		if !strings.Contains(logs.String(), `"level":"ERROR"`) {
			t.Errorf("expected an ERROR log line, got:\n%s", logs.String())
		}
	})
}

func TestAccessLogIsStructuredJSON(t *testing.T) {
	s, logs := newTestServer(t, config.Config{})
	do(t, s, http.MethodGet, "/", map[string]string{"X-Request-ID": "req-123"})

	var entry map[string]any
	line := strings.TrimSpace(logs.String())
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		t.Fatalf("log line is not JSON: %v (%q)", err, line)
	}
	for k, want := range map[string]any{
		"msg":        "http_request",
		"level":      "INFO",
		"method":     "GET",
		"path":       "/",
		"route":      "/",
		"status":     float64(200),
		"request_id": "req-123",
	} {
		if entry[k] != want {
			t.Errorf("log[%q] = %v, want %v", k, entry[k], want)
		}
	}
	if _, ok := entry["duration_ms"]; !ok {
		t.Error("log entry has no duration_ms field")
	}
}

func TestRequestIDIsGeneratedAndEchoed(t *testing.T) {
	s, _ := newTestServer(t, config.Config{})
	rec := do(t, s, http.MethodGet, "/", nil)
	if id := rec.Header().Get("X-Request-ID"); len(id) < 16 {
		t.Errorf("X-Request-ID = %q, want a generated id", id)
	}
}

// Client-supplied ids end up in logs, so anything unusual is replaced rather
// than trusted.
func TestUnsafeRequestIDIsReplaced(t *testing.T) {
	s, _ := newTestServer(t, config.Config{})
	bad := "evil\"id with spaces"
	rec := do(t, s, http.MethodGet, "/", map[string]string{"X-Request-ID": bad})
	if got := rec.Header().Get("X-Request-ID"); got == bad || got == "" {
		t.Errorf("X-Request-ID = %q, want a freshly generated id", got)
	}
}

// recordSpans installs a tracer provider that keeps finished spans in
// memory for the duration of one test.
func recordSpans(t *testing.T) *tracetest.SpanRecorder {
	t.Helper()
	recorder := tracetest.NewSpanRecorder()
	otel.SetTracerProvider(sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(recorder)))
	// The process-wide provider cannot be put back to its initial state, so
	// the test leaves one that records nothing, which behaves the same.
	t.Cleanup(func() { otel.SetTracerProvider(noop.NewTracerProvider()) })
	return recorder
}

func lastLogEntry(t *testing.T, logs *bytes.Buffer) map[string]any {
	t.Helper()
	lines := strings.Split(strings.TrimSpace(logs.String()), "\n")
	var entry map[string]any
	if err := json.Unmarshal([]byte(lines[len(lines)-1]), &entry); err != nil {
		t.Fatalf("log line is not JSON: %v (%q)", err, lines[len(lines)-1])
	}
	return entry
}

func TestRequestProducesASpanNamedAfterTheRoute(t *testing.T) {
	recorder := recordSpans(t)
	s, logs := newTestServer(t, config.Config{})

	do(t, s, http.MethodGet, "/", map[string]string{"X-Request-ID": "req-456"})

	spans := recorder.Ended()
	if len(spans) != 1 {
		t.Fatalf("recorded %d spans, want 1", len(spans))
	}
	if got := spans[0].Name(); got != "GET /" {
		t.Errorf("span name = %q, want %q", got, "GET /")
	}
	// The log line and the span must point at each other.
	traceID := spans[0].SpanContext().TraceID().String()
	if got := lastLogEntry(t, logs)["trace_id"]; got != traceID {
		t.Errorf("log trace_id = %v, want %s", got, traceID)
	}
	attrs := map[string]string{}
	for _, kv := range spans[0].Attributes() {
		attrs[string(kv.Key)] = kv.Value.AsString()
	}
	if attrs["request.id"] != "req-456" {
		t.Errorf("span attribute request.id = %q, want req-456", attrs["request.id"])
	}
}

func TestUnknownPathsShareOneSpanName(t *testing.T) {
	recorder := recordSpans(t)
	s, _ := newTestServer(t, config.Config{})

	do(t, s, http.MethodGet, "/wp-login.php", nil)
	do(t, s, http.MethodGet, "/.env", nil)

	for _, span := range recorder.Ended() {
		if span.Name() != "GET unmatched" {
			t.Errorf("span name = %q, want %q", span.Name(), "GET unmatched")
		}
	}
	if n := len(recorder.Ended()); n != 2 {
		t.Errorf("recorded %d spans, want 2", n)
	}
}

func TestHealthAndMetricsAreNotTraced(t *testing.T) {
	recorder := recordSpans(t)
	s, logs := newTestServer(t, config.Config{})

	do(t, s, http.MethodGet, "/health", nil)
	do(t, s, http.MethodGet, "/metrics", nil)

	if n := len(recorder.Ended()); n != 0 {
		t.Errorf("recorded %d spans for /health and /metrics, want 0", n)
	}
	if _, ok := lastLogEntry(t, logs)["trace_id"]; ok {
		t.Error("an untraced request logged a trace_id")
	}
}

func TestLogHasNoTraceIDWhenTracingIsOff(t *testing.T) {
	otel.SetTracerProvider(noop.NewTracerProvider())
	s, logs := newTestServer(t, config.Config{})

	do(t, s, http.MethodGet, "/", nil)

	if got, ok := lastLogEntry(t, logs)["trace_id"]; ok {
		t.Errorf("log has trace_id %v although no tracer is installed", got)
	}
}
