package tracing

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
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

func TestSpansAreSentToTheTracesPathOfTheEndpoint(t *testing.T) {
	// A stand-in for the trace backend that records where it was called.
	paths := make(chan string, 1)
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case paths <- r.Method + " " + r.URL.Path:
		default:
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer backend.Close()

	// A trailing slash on the base URL must not produce a double slash.
	shutdown, err := Setup(context.Background(), backend.URL+"/", testService, discardLogger())
	if err != nil {
		t.Fatalf("Setup returned an error: %v", err)
	}
	_, span := otel.Tracer("test").Start(context.Background(), "unit-test")
	span.End()

	// Shutdown flushes the batch, so the span is sent before it returns.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := shutdown(ctx); err != nil {
		t.Fatalf("shutdown returned an error: %v", err)
	}

	select {
	case got := <-paths:
		if got != "POST /v1/traces" {
			t.Errorf("exporter called %q, want %q", got, "POST /v1/traces")
		}
	default:
		t.Fatal("the trace backend received no request")
	}
}
