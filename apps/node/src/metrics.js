import client from '@prometheus-io/client';

/**
 * Creates every Prometheus series the service exports.
 *
 * Label design: only method, path and status are used, and path is the
 * matched route (a fixed, small set) rather than the raw URL. That keeps the
 * number of time series bounded no matter what clients request.
 *
 * A private registry (instead of the global default) keeps tests isolated.
 */
export function createMetrics({ version, environment }) {
  const registry = new client.Registry();

  // Runtime and process metrics: event-loop lag, GC, memory, CPU, open fds.
  client.collectDefaultMetrics({ register: registry });

  const requests = new client.Counter({
    name: 'http_requests_total',
    help: 'Total HTTP requests handled, by method, route and status code.',
    labelNames: ['method', 'path', 'status'],
    registers: [registry],
  });

  const errors = new client.Counter({
    name: 'http_request_errors_total',
    help: 'HTTP requests that ended in a server error (5xx), by method, route and status code.',
    labelNames: ['method', 'path', 'status'],
    registers: [registry],
  });

  const duration = new client.Histogram({
    name: 'http_request_duration_seconds',
    help: 'HTTP request latency in seconds, by method and route.',
    labelNames: ['method', 'path'],
    // 1 ms to 5 s: fine-grained where a small JSON API normally lives, with
    // a long tail to make slow requests visible.
    buckets: [0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5],
    registers: [registry],
  });

  const inFlight = new client.Gauge({
    name: 'http_requests_in_flight',
    help: 'HTTP requests currently being handled.',
    registers: [registry],
  });

  // Constant 1 whose labels carry build metadata, so dashboards can show
  // which version is running.
  new client.Gauge({
    name: 'app_info',
    help: 'Build and runtime information about the service (value is always 1).',
    labelNames: ['version', 'environment'],
    registers: [registry],
  }).set({ version, environment }, 1);

  return { registry, requests, errors, duration, inFlight };
}
