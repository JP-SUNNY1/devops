package server

import (
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"

	"github.com/jp-sunny1/devops/apps/go/internal/version"
)

// metrics groups every Prometheus series the service exports.
//
// Label design: only method, path and status are used, and path is the
// matched route (a fixed, small set) rather than the raw URL. That keeps the
// number of time series bounded no matter what clients request.
type metrics struct {
	registry *prometheus.Registry

	requests *prometheus.CounterVec   // every handled request
	errors   *prometheus.CounterVec   // requests answered with a 5xx
	duration *prometheus.HistogramVec // request latency
	inFlight prometheus.Gauge         // requests being handled right now
}

func newMetrics(environment string) *metrics {
	// A private registry (instead of the global default) keeps tests isolated
	// and makes it explicit which collectors are exported.
	reg := prometheus.NewRegistry()

	m := &metrics{
		registry: reg,
		requests: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_requests_total",
			Help: "Total HTTP requests handled, by method, route and status code.",
		}, []string{"method", "path", "status"}),
		errors: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_request_errors_total",
			Help: "HTTP requests that ended in a server error (5xx), by method, route and status code.",
		}, []string{"method", "path", "status"}),
		duration: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name: "http_request_duration_seconds",
			Help: "HTTP request latency in seconds, by method and route.",
			// Buckets from 1 ms to 5 s: fine-grained where a small JSON API
			// normally lives, with a long tail to make slow requests visible.
			Buckets: []float64{0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5},
		}, []string{"method", "path"}),
		inFlight: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "http_requests_in_flight",
			Help: "HTTP requests currently being handled.",
		}),
	}

	// app_info is a constant 1 whose labels carry build metadata. Dashboards
	// join on it to show which version is running and to mark deployments.
	info := prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "app_info",
		Help: "Build and runtime information about the service (value is always 1).",
	}, []string{"version", "environment"})
	info.WithLabelValues(version.Version, environment).Set(1)

	reg.MustRegister(
		m.requests, m.errors, m.duration, m.inFlight, info,
		// Runtime and process metrics: goroutines, GC, memory, CPU, open fds.
		collectors.NewGoCollector(),
		collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}),
	)
	return m
}
