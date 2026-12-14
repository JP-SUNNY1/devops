import { randomBytes, timingSafeEqual } from 'node:crypto';
import express from 'express';
import { createMetrics } from './metrics.js';

const SAFE_REQUEST_ID = /^[A-Za-z0-9._-]{1,64}$/;

/**
 * Builds the Express application: handlers plus the middleware that gives
 * every request a structured log line and Prometheus metrics.
 *
 * @returns {{ app: import('express').Express, setDraining: () => void }}
 */
export function createApp(config, logger) {
  const metrics = createMetrics(config);
  const app = express();

  // Once shutdown begins /health answers 503, so no new traffic is routed
  // here while open requests finish.
  let draining = false;

  app.disable('x-powered-by'); // do not advertise the framework

  // --- middleware: request id ----------------------------------------------
  // Every request carries an id that appears in the response header and in
  // its log line. A well-formed client-supplied id is kept (it may come from
  // an upstream proxy); anything else is replaced.
  app.use((req, res, next) => {
    const given = req.get('x-request-id') ?? '';
    req.id = SAFE_REQUEST_ID.test(given) ? given : randomBytes(16).toString('hex');
    res.set('X-Request-ID', req.id);
    next();
  });

  // --- middleware: logs and metrics ----------------------------------------
  app.use((req, res, next) => {
    const start = process.hrtime.bigint();
    metrics.inFlight.inc();

    // 'close' fires exactly once per response, including when the client
    // disconnects early, so the in-flight gauge can never drift.
    res.once('close', () => {
      metrics.inFlight.dec();
      const seconds = Number(process.hrtime.bigint() - start) / 1e9;
      // req.route is only set when a route matched; everything else shares
      // one label value so random URLs cannot create unbounded series.
      const route = req.route?.path ?? 'unmatched';
      const internal = route === '/health' || route === '/metrics';
      const status = res.statusCode;

      // Health probes and Prometheus scrapes are infrastructure noise, not
      // user traffic: kept out of request metrics, logged at debug only.
      if (!internal) {
        const labels = { method: req.method, path: route };
        metrics.requests.inc({ ...labels, status });
        metrics.duration.observe(labels, seconds);
        if (status >= 500) metrics.errors.inc({ ...labels, status });
      }

      let level = 'info';
      if (internal) level = 'debug';
      else if (status >= 500) level = 'error';
      else if (status >= 400) level = 'warn';

      logger[level](
        {
          method: req.method,
          path: req.path,
          route,
          status,
          duration_ms: Math.round(seconds * 1e6) / 1e3,
          bytes: Number(res.get('content-length') ?? 0),
          request_id: req.id,
          remote_addr: req.socket.remoteAddress,
          user_agent: req.get('user-agent') ?? '',
        },
        'http_request',
      );
    });
    next();
  });

  // --- handlers -------------------------------------------------------------
  app.get('/', (_req, res) => {
    res.json({ message: 'Hello from DevOps Task!', status: 'running', version: config.version });
  });

  // Used for both liveness and readiness. The process has no external
  // dependencies, so "can it answer HTTP and is it not shutting down" is the
  // whole truth about its health.
  app.get('/health', (_req, res) => {
    if (draining) return res.status(503).json({ status: 'shutting_down' });
    return res.json({ status: 'ok' });
  });

  app.get('/metrics', async (_req, res) => {
    res.set('Content-Type', metrics.registry.contentType);
    res.send(await metrics.registry.metrics());
  });

  // Deliberately answers 500 so the error-rate dashboard, alert and log
  // pipeline can be demonstrated end to end. Off by default: with no
  // DEBUG_TOKEN it behaves like any unknown URL. When enabled, the token is
  // compared in constant time.
  app.get('/debug/fail', (req, res) => {
    if (!config.debugToken) return res.status(404).json({ error: 'not found' });
    if (!tokensMatch(req.get('x-debug-token') ?? '', config.debugToken)) {
      return res.status(403).json({ error: 'forbidden' });
    }
    logger.error(
      { request_id: req.id, route: '/debug/fail' },
      'simulated failure triggered through the debug endpoint',
    );
    return res.status(500).json({ error: 'simulated failure' });
  });

  // A known path with the wrong method is 405; everything else is 404.
  const knownPaths = new Set(['/', '/health', '/metrics', '/debug/fail']);
  app.use((req, res) => {
    if (knownPaths.has(req.path)) {
      return res.status(405).set('Allow', 'GET').json({ error: 'method not allowed' });
    }
    return res.status(404).json({ error: 'not found' });
  });

  // Express calls this for any error thrown in a handler: log it and answer
  // 500 instead of leaking a stack trace to the client.
  app.use((err, req, res, _next) => {
    logger.error({ err, request_id: req.id, path: req.path }, 'unhandled error while handling request');
    res.status(500).json({ error: 'internal server error' });
  });

  return {
    app,
    setDraining: () => {
      draining = true;
    },
  };
}

function tokensMatch(given, expected) {
  const a = Buffer.from(given);
  const b = Buffer.from(expected);
  // timingSafeEqual requires equal lengths; checking length first leaks only
  // the length, never the content.
  return a.length === b.length && timingSafeEqual(a, b);
}
