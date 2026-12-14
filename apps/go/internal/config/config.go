// Package config reads every runtime setting from environment variables
// (twelve-factor style) and validates it once at startup, so a bad value
// fails fast with a clear message instead of misbehaving later.
package config

import (
	"fmt"
	"log/slog"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Config is the complete runtime configuration of the service.
type Config struct {
	// Port is the TCP port the HTTP server listens on (PORT, default 8080).
	Port int
	// LogLevel is the minimum level that gets logged (LOG_LEVEL, default info).
	LogLevel slog.Level
	// Environment is a free-form name such as staging or production (APP_ENV).
	Environment string
	// ShutdownTimeout is how long in-flight requests get to finish after
	// SIGTERM before the process exits anyway (SHUTDOWN_TIMEOUT, default 10s).
	ShutdownTimeout time.Duration
	// DebugToken enables the fault-injection endpoint when non-empty
	// (DEBUG_TOKEN). It is a secret: callers must present it in a header.
	DebugToken string
	// TracingEndpoint is the base URL of an OTLP/HTTP receiver, for example
	// http://tempo:4318 (OTEL_EXPORTER_OTLP_ENDPOINT, the standard
	// OpenTelemetry variable). Empty means tracing is off.
	TracingEndpoint string
}

var environmentPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,31}$`)

// Load builds a Config from getenv (pass os.Getenv in production).
// Taking the lookup function as a parameter keeps the package testable
// without mutating the real process environment.
func Load(getenv func(string) string) (Config, error) {
	cfg := Config{
		Port:            8080,
		LogLevel:        slog.LevelInfo,
		Environment:     "development",
		ShutdownTimeout: 10 * time.Second,
		DebugToken:      getenv("DEBUG_TOKEN"),
	}

	if v := getenv("PORT"); v != "" {
		port, err := strconv.Atoi(v)
		if err != nil || port < 1 || port > 65535 {
			return Config{}, fmt.Errorf("PORT must be a number between 1 and 65535, got %q", v)
		}
		cfg.Port = port
	}

	if v := getenv("LOG_LEVEL"); v != "" {
		level, err := parseLevel(v)
		if err != nil {
			return Config{}, err
		}
		cfg.LogLevel = level
	}

	if v := getenv("APP_ENV"); v != "" {
		if !environmentPattern.MatchString(v) {
			return Config{}, fmt.Errorf("APP_ENV must match %s, got %q", environmentPattern, v)
		}
		cfg.Environment = v
	}

	if v := getenv("SHUTDOWN_TIMEOUT"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			return Config{}, fmt.Errorf("SHUTDOWN_TIMEOUT must be a positive duration such as 10s, got %q", v)
		}
		cfg.ShutdownTimeout = d
	}

	if v := getenv("OTEL_EXPORTER_OTLP_ENDPOINT"); v != "" {
		u, err := url.Parse(v)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return Config{}, fmt.Errorf("OTEL_EXPORTER_OTLP_ENDPOINT must be an http(s) URL such as http://tempo:4318, got %q", v)
		}
		cfg.TracingEndpoint = v
	}

	return cfg, nil
}

func parseLevel(v string) (slog.Level, error) {
	switch strings.ToLower(v) {
	case "debug":
		return slog.LevelDebug, nil
	case "info":
		return slog.LevelInfo, nil
	case "warn", "warning":
		return slog.LevelWarn, nil
	case "error":
		return slog.LevelError, nil
	default:
		return 0, fmt.Errorf("LOG_LEVEL must be one of debug, info, warn, error, got %q", v)
	}
}
