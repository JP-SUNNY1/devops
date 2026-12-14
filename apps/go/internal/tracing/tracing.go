// Package tracing sets up OpenTelemetry tracing. It does nothing unless an
// OTLP endpoint is configured, so the service runs unchanged without a
// trace backend.
package tracing

import (
	"context"
	"fmt"
	"log/slog"
	"strings"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
)

// Service describes the process that emits the spans.
type Service struct {
	Name        string
	Version     string
	Environment string
}

// Setup installs the global tracer provider and returns a function that
// flushes the remaining spans and stops it.
//
// endpoint is the base URL of an OTLP/HTTP receiver, for example
// http://tempo:4318; its form is validated by the config package. With an
// empty endpoint tracing stays off and the returned function does nothing. The sampler follows the standard
// OTEL_TRACES_SAMPLER and OTEL_TRACES_SAMPLER_ARG variables (default: every
// trace is kept).
func Setup(ctx context.Context, endpoint string, svc Service, logger *slog.Logger) (func(context.Context) error, error) {
	if endpoint == "" {
		return func(context.Context) error { return nil }, nil
	}

	// The endpoint is a base URL, as the OpenTelemetry specification defines
	// OTEL_EXPORTER_OTLP_ENDPOINT: the signal's own path is added to it.
	exporter, err := otlptracehttp.New(ctx,
		otlptracehttp.WithEndpointURL(strings.TrimSuffix(endpoint, "/")+"/v1/traces"))
	if err != nil {
		return nil, fmt.Errorf("create the OTLP exporter for %s: %w", endpoint, err)
	}
	res, err := resource.New(ctx, resource.WithAttributes(
		attribute.String("service.name", svc.Name),
		attribute.String("service.version", svc.Version),
		attribute.String("deployment.environment.name", svc.Environment),
	))
	if err != nil {
		return nil, fmt.Errorf("describe the service for tracing: %w", err)
	}

	provider := sdktrace.NewTracerProvider(
		// Spans are sent in batches from a background goroutine, so a slow
		// or absent trace backend never slows a request down.
		sdktrace.WithBatcher(exporter),
		sdktrace.WithResource(res),
	)
	otel.SetTracerProvider(provider)
	// W3C `traceparent` header: continue a trace started by the caller.
	otel.SetTextMapPropagator(propagation.TraceContext{})
	// Export failures go to the structured log instead of the SDK's default,
	// which prints plain text to stderr and would break the JSON log stream.
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) {
		logger.Warn("tracing export failed", "error", err.Error())
	}))

	return provider.Shutdown, nil
}
