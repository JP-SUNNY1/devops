package tracing

import (
	"context"
	"io"
	"log/slog"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
)

var testService = Service{Name: "devops-task", Version: "test", Environment: "test"}

func discardLogger() *slog.Logger { return slog.New(slog.NewJSONHandler(io.Discard, nil)) }

func TestSetupWithoutEndpointDoesNothing(t *testing.T) {
	before := otel.GetTracerProvider()

	shutdown, err := Setup(context.Background(), "", testService, discardLogger())
	if err != nil {
		t.Fatalf("Setup returned an error: %v", err)
	}
	if otel.GetTracerProvider() != before {
		t.Fatal("the global tracer provider was replaced although tracing is off")
	}
	if err := shutdown(context.Background()); err != nil {
		t.Fatalf("shutdown returned an error: %v", err)
	}
}

func TestSetupWithEndpointInstallsAProvider(t *testing.T) {
	// Nothing listens here. Setup must still succeed: the exporter connects
	// lazily, so a trace backend that is down cannot stop the service from
	// starting.
	shutdown, err := Setup(context.Background(), "http://127.0.0.1:1", testService, discardLogger())
	if err != nil {
		t.Fatalf("Setup returned an error: %v", err)
	}
	if _, ok := otel.GetTracerProvider().(*sdktrace.TracerProvider); !ok {
		t.Fatalf("global tracer provider is %T, want the SDK provider", otel.GetTracerProvider())
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	// No span was recorded, so there is nothing to flush and shutdown is clean.
	if err := shutdown(ctx); err != nil {
		t.Fatalf("shutdown returned an error: %v", err)
	}
}
