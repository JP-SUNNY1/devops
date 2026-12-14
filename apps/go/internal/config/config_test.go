package config

import (
	"log/slog"
	"testing"
	"time"
)

// env builds a getenv function from a map, so tests never touch the real environment.
func env(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

func TestLoadDefaults(t *testing.T) {
	cfg, err := Load(env(nil))
	if err != nil {
		t.Fatalf("Load() with empty env returned error: %v", err)
	}
	if cfg.Port != 8080 {
		t.Errorf("Port = %d, want 8080", cfg.Port)
	}
	if cfg.LogLevel != slog.LevelInfo {
		t.Errorf("LogLevel = %v, want info", cfg.LogLevel)
	}
	if cfg.Environment != "development" {
		t.Errorf("Environment = %q, want development", cfg.Environment)
	}
	if cfg.ShutdownTimeout != 10*time.Second {
		t.Errorf("ShutdownTimeout = %v, want 10s", cfg.ShutdownTimeout)
	}
	if cfg.DebugToken != "" {
		t.Errorf("DebugToken = %q, want empty (debug endpoint disabled)", cfg.DebugToken)
	}
	if cfg.TracingEndpoint != "" {
		t.Errorf("TracingEndpoint = %q, want empty (tracing off)", cfg.TracingEndpoint)
	}
}

func TestLoadOverrides(t *testing.T) {
	cfg, err := Load(env(map[string]string{
		"PORT":             "9000",
		"LOG_LEVEL":        "DEBUG",
		"APP_ENV":          "production",
		"SHUTDOWN_TIMEOUT": "25s",
		"DEBUG_TOKEN":      "s3cret",

		"OTEL_EXPORTER_OTLP_ENDPOINT": "http://tempo:4318",
	}))
	if err != nil {
		t.Fatalf("Load() returned error: %v", err)
	}
	if cfg.Port != 9000 {
		t.Errorf("Port = %d, want 9000", cfg.Port)
	}
	if cfg.LogLevel != slog.LevelDebug {
		t.Errorf("LogLevel = %v, want debug", cfg.LogLevel)
	}
	if cfg.Environment != "production" {
		t.Errorf("Environment = %q, want production", cfg.Environment)
	}
	if cfg.ShutdownTimeout != 25*time.Second {
		t.Errorf("ShutdownTimeout = %v, want 25s", cfg.ShutdownTimeout)
	}
	if cfg.DebugToken != "s3cret" {
		t.Errorf("DebugToken = %q, want s3cret", cfg.DebugToken)
	}
	if cfg.TracingEndpoint != "http://tempo:4318" {
		t.Errorf("TracingEndpoint = %q, want http://tempo:4318", cfg.TracingEndpoint)
	}
}

func TestLoadRejectsInvalidValues(t *testing.T) {
	cases := map[string]map[string]string{
		"port not a number":          {"PORT": "eighty"},
		"port out of range":          {"PORT": "70000"},
		"port zero":                  {"PORT": "0"},
		"unknown log level":          {"LOG_LEVEL": "loud"},
		"bad shutdown timeout":       {"SHUTDOWN_TIMEOUT": "soon"},
		"negative shutdown":          {"SHUTDOWN_TIMEOUT": "-5s"},
		"environment with spaces":    {"APP_ENV": "my env"},
		"tracing endpoint no scheme": {"OTEL_EXPORTER_OTLP_ENDPOINT": "tempo:4318"},
		"tracing endpoint not http":  {"OTEL_EXPORTER_OTLP_ENDPOINT": "ftp://tempo"},
	}
	for name, vars := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := Load(env(vars)); err == nil {
				t.Errorf("Load(%v) returned nil error, want a validation error", vars)
			}
		})
	}
}
