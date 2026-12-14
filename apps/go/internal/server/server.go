// Package server contains the HTTP handlers and the middleware that gives
// every request a structured log line and Prometheus metrics.
package server

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"log/slog"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus/promhttp"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"github.com/jp-sunny1/devops/apps/go/internal/config"
	"github.com/jp-sunny1/devops/apps/go/internal/version"
)

// Server wires configuration, logging and metrics into one http.Handler.
type Server struct {
	cfg     config.Config
	log     *slog.Logger
	metrics *metrics
	handler http.Handler

	// draining flips to true when shutdown begins. /health then answers 503
	// so that no new traffic is routed here while open requests finish.
	draining atomic.Bool
}

// New builds a ready-to-serve Server.
func New(cfg config.Config, logger *slog.Logger) *Server {
	s := &Server{cfg: cfg, log: logger, metrics: newMetrics(cfg.Environment)}

	// Go's router matches on method and exact path. "{$}" anchors the pattern
	// so "GET /{$}" matches only "/", not every path below it.
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", s.handleRoot)
	mux.HandleFunc("GET /health", s.handleHealth)
	mux.Handle("GET /metrics", promhttp.HandlerFor(s.metrics.registry, promhttp.HandlerOpts{}))
	mux.HandleFunc("GET /debug/fail", s.handleDebugFail)

	// Middleware runs outside-in: request id, then tracing, then observation
	// (logs and metrics), then panic recovery closest to the handlers so
	// that a panic is still recorded as a 500 by the observer.
	//
	// Tracing sits outside the observer so that the log line the observer
	// writes can carry the trace id. It uses the global tracer provider,
	// which records nothing until tracing.Setup installs a real one. Health
	// probes and metric scrapes are never traced: they are frequent and
	// never the request someone is looking for.
	traced := otelhttp.NewHandler(s.observe(s.recoverPanic(mux)), "http.request",
		otelhttp.WithFilter(func(r *http.Request) bool {
			return r.URL.Path != "/health" && r.URL.Path != "/metrics"
		}),
		// The span is named after the matched route ("GET /"), never the raw
		// path: like a metric label, a span name must have few distinct
		// values. The library calls this again once the router has matched.
		otelhttp.WithSpanNameFormatter(func(_ string, r *http.Request) string {
			return r.Method + " " + routeLabel(r)
		}),
	)
	s.handler = s.withRequestID(traced)
	return s
}

// Handler returns the fully wrapped HTTP handler.
func (s *Server) Handler() http.Handler { return s.handler }

// SetDraining marks the server as shutting down (see Server.draining).
func (s *Server) SetDraining() { s.draining.Store(true) }

// --- handlers ---------------------------------------------------------------

func (s *Server) handleRoot(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{
		"message": "Hello from DevOps Task!",
		"status":  "running",
		"version": version.Version,
	})
}

// handleHealth is used for both liveness and readiness. The process has no
// external dependencies, so "can it answer HTTP and is it not shutting down"
// is the whole truth about its health.
func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "shutting_down"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleDebugFail deliberately answers 500 so the error-rate dashboard,
// alert and log pipeline can be demonstrated end to end.
//
// It is off by default: with no DEBUG_TOKEN configured it behaves like any
// unknown URL (404). When enabled, callers must send the token in the
// X-Debug-Token header, compared in constant time.
func (s *Server) handleDebugFail(w http.ResponseWriter, r *http.Request) {
	if s.cfg.DebugToken == "" {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "not found"})
		return
	}
	given := r.Header.Get("X-Debug-Token")
	if subtle.ConstantTimeCompare([]byte(given), []byte(s.cfg.DebugToken)) != 1 {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "forbidden"})
		return
	}
	s.log.Error("simulated failure triggered through the debug endpoint",
		"request_id", w.Header().Get("X-Request-ID"),
		"route", "/debug/fail",
	)
	writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "simulated failure"})
}

// --- middleware -------------------------------------------------------------

var safeRequestID = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)

// withRequestID makes sure every request carries an id that appears in the
// response header and in every log line, so one request can be traced
// through the logs. A well-formed client-supplied id is kept (it may come
// from an upstream proxy); anything else is replaced.
func (s *Server) withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := r.Header.Get("X-Request-ID")
		if !safeRequestID.MatchString(id) {
			id = newRequestID()
		}
		w.Header().Set("X-Request-ID", id)
		next.ServeHTTP(w, r)
	})
}

// observe records one log line and the request metrics for each request.
func (s *Server) observe(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}

		s.metrics.inFlight.Inc()
		next.ServeHTTP(rec, r)
		s.metrics.inFlight.Dec()

		elapsed := time.Since(start)
		route := routeLabel(r)
		internal := route == "/health" || route == "/metrics"

		// The request id on the span lets a trace be found from the id a
		// client reports. Without a tracer this call does nothing.
		span := trace.SpanFromContext(r.Context())
		span.SetAttributes(attribute.String("request.id", w.Header().Get("X-Request-ID")))

		// Health probes and Prometheus scrapes are infrastructure noise, not
		// user traffic: they are kept out of the request metrics and only
		// logged at debug level.
		if !internal {
			status := strconv.Itoa(rec.status)
			s.metrics.requests.WithLabelValues(r.Method, route, status).Inc()
			s.metrics.duration.WithLabelValues(r.Method, route).Observe(elapsed.Seconds())
			if rec.status >= http.StatusInternalServerError {
				s.metrics.errors.WithLabelValues(r.Method, route, status).Inc()
			}
		}

		level := slog.LevelInfo
		switch {
		case internal:
			level = slog.LevelDebug
		case rec.status >= http.StatusInternalServerError:
			level = slog.LevelError
		case rec.status >= http.StatusBadRequest:
			level = slog.LevelWarn
		}
		attrs := []slog.Attr{
			slog.String("method", r.Method),
			slog.String("path", r.URL.Path),
			slog.String("route", route),
			slog.Int("status", rec.status),
			slog.Float64("duration_ms", float64(elapsed.Microseconds())/1000),
			slog.Int("bytes", rec.bytes),
			slog.String("request_id", w.Header().Get("X-Request-ID")),
			slog.String("remote_addr", r.RemoteAddr),
			slog.String("user_agent", r.UserAgent()),
		}
		// The link from this log line to its trace. Absent when the request
		// is not traced, so the field never holds an empty value.
		if sc := span.SpanContext(); sc.IsValid() {
			attrs = append(attrs, slog.String("trace_id", sc.TraceID().String()))
		}
		s.log.LogAttrs(r.Context(), level, "http_request", attrs...)
	})
}

// recoverPanic turns a panic in a handler into a logged 500 instead of a
// dropped connection.
func (s *Server) recoverPanic(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if v := recover(); v != nil {
				s.log.Error("panic while handling request",
					"panic", v,
					"request_id", w.Header().Get("X-Request-ID"),
					"path", r.URL.Path,
				)
				writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "internal server error"})
			}
		}()
		next.ServeHTTP(w, r)
	})
}

// --- helpers ----------------------------------------------------------------

// routeLabel returns the matched route for use as a metric label and log
// field. The router stores the pattern it matched (for example "GET /{$}")
// on the request; requests that matched nothing all become "unmatched".
func routeLabel(r *http.Request) string {
	if r.Pattern == "" {
		return "unmatched"
	}
	_, path, found := strings.Cut(r.Pattern, " ")
	if !found {
		path = r.Pattern
	}
	return strings.TrimSuffix(path, "{$}")
}

// statusRecorder remembers the status code and body size a handler wrote,
// because http.ResponseWriter does not expose them afterwards.
type statusRecorder struct {
	http.ResponseWriter
	status int
	bytes  int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func (r *statusRecorder) Write(b []byte) (int, error) {
	n, err := r.ResponseWriter.Write(b)
	r.bytes += n
	return n, err
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	// Encoding a map of strings cannot fail; a write error means the client
	// went away, which there is nothing useful to do about.
	_ = json.NewEncoder(w).Encode(body)
}

func newRequestID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b) // crypto/rand.Read never returns an error on supported platforms
	return hex.EncodeToString(b)
}
