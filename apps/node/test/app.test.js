import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { Writable } from 'node:stream';
import { createApp } from '../src/app.js';
import { loadConfig } from '../src/config.js';
import { createLogger } from '../src/logger.js';

/**
 * Starts the app on a random free port and returns helpers to call it and
 * to read the JSON log lines it produced.
 */
async function startServer(env = {}) {
  const config = loadConfig({ LOG_LEVEL: 'debug', APP_VERSION: '9.9.9', APP_ENV: 'test', ...env });
  const lines = [];
  const sink = new Writable({
    write(chunk, _enc, done) {
      lines.push(...chunk.toString().split('\n').filter(Boolean));
      done();
    },
  });
  const { app, setDraining } = createApp(config, createLogger(config, sink));
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const base = `http://127.0.0.1:${server.address().port}`;
  return {
    setDraining,
    get: (path, headers = {}) => fetch(base + path, { headers }),
    request: (method, path) => fetch(base + path, { method }),
    logs: () => lines.map((l) => JSON.parse(l)),
    close: () => new Promise((resolve) => server.close(resolve)),
    scrape: async () => (await fetch(`${base}/metrics`)).text(),
  };
}

// The access log is written when the response closes, just after the client
// has the body, so give the event loop a moment before reading logs/metrics.
const settle = () => new Promise((resolve) => setTimeout(resolve, 20));

describe('endpoints', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  test('GET / returns message, status and version', async () => {
    const res = await s.get('/');
    assert.equal(res.status, 200);
    assert.match(res.headers.get('content-type'), /^application\/json/);
    assert.deepEqual(await res.json(), {
      message: 'Hello from DevOps Task!',
      status: 'running',
      version: '9.9.9',
    });
  });

  test('GET /health is ok while serving', async () => {
    const res = await s.get('/health');
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), { status: 'ok' });
  });

  test('unknown paths are 404 and the wrong method is 405', async () => {
    assert.equal((await s.get('/nope')).status, 404);
    assert.equal((await s.request('POST', '/')).status, 405);
  });

  test('a request id is generated and echoed', async () => {
    const res = await s.get('/');
    assert.ok(res.headers.get('x-request-id').length >= 16);
  });

  test('a well-formed client request id is kept, an unsafe one is replaced', async () => {
    const kept = await s.get('/', { 'X-Request-ID': 'req-123' });
    assert.equal(kept.headers.get('x-request-id'), 'req-123');
    const replaced = await s.get('/', { 'X-Request-ID': 'evil id with spaces' });
    assert.notEqual(replaced.headers.get('x-request-id'), 'evil id with spaces');
  });

  test('the framework is not advertised', async () => {
    assert.equal((await s.get('/')).headers.get('x-powered-by'), null);
  });
});

// Once shutdown starts the health check must fail, so load balancers and
// Kubernetes stop sending new traffic while in-flight requests finish.
test('GET /health fails while draining', async () => {
  const s = await startServer();
  s.setDraining();
  const res = await s.get('/health');
  assert.equal(res.status, 503);
  await s.close();
});

describe('metrics', () => {
  test('request, error and latency series are exposed', async () => {
    const s = await startServer({ DEBUG_TOKEN: 'tok' });
    await s.get('/');
    await s.get('/');
    await s.get('/debug/fail', { 'X-Debug-Token': 'tok' });
    await settle();

    const body = await s.scrape();
    for (const want of [
      'http_requests_total{method="GET",path="/",status="200"} 2',
      'http_requests_total{method="GET",path="/debug/fail",status="500"} 1',
      'http_request_errors_total{method="GET",path="/debug/fail",status="500"} 1',
      'http_request_duration_seconds_bucket{le="+Inf",method="GET",path="/"} 2',
      'http_request_duration_seconds_count{method="GET",path="/"} 2',
      'app_info{version="9.9.9",environment="test"} 1',
    ]) {
      assert.ok(body.includes(want), `metrics output is missing: ${want}`);
    }
    await s.close();
  });

  // Probes and scrapes would drown real traffic in the dashboards.
  test('health checks and scrapes are not counted as traffic', async () => {
    const s = await startServer();
    await s.get('/health');
    await s.scrape();
    await settle();
    const body = await s.scrape();
    assert.ok(!body.includes('path="/health"'));
    assert.ok(!body.includes('path="/metrics"'));
    await s.close();
  });

  // Otherwise a scanner hitting random URLs would create unbounded series.
  test('unknown paths share one label value', async () => {
    const s = await startServer();
    for (const p of ['/nope', '/wp-login.php', '/a/b/c']) await s.get(p);
    await settle();
    const body = await s.scrape();
    assert.ok(body.includes('http_requests_total{method="GET",path="unmatched",status="404"} 3'));
    assert.ok(!body.includes('wp-login'), 'raw request path leaked into a metric label');
    await s.close();
  });
});

describe('GET /debug/fail', () => {
  test('is disabled when no token is configured', async () => {
    const s = await startServer();
    assert.equal((await s.get('/debug/fail', { 'X-Debug-Token': '' })).status, 404);
    await s.close();
  });

  test('rejects a wrong token', async () => {
    const s = await startServer({ DEBUG_TOKEN: 'right' });
    assert.equal((await s.get('/debug/fail', { 'X-Debug-Token': 'wrong' })).status, 403);
    await s.close();
  });

  test('returns 500 and logs an error with the right token', async () => {
    const s = await startServer({ DEBUG_TOKEN: 'right' });
    assert.equal((await s.get('/debug/fail', { 'X-Debug-Token': 'right' })).status, 500);
    await settle();
    assert.ok(s.logs().some((l) => l.level === 'ERROR'));
    await s.close();
  });
});

test('the access log is structured JSON with the expected fields', async () => {
  const s = await startServer();
  await s.get('/', { 'X-Request-ID': 'req-123' });
  await settle();
  const entry = s.logs().find((l) => l.msg === 'http_request');
  assert.ok(entry, 'no http_request log line was written');
  assert.equal(entry.level, 'INFO');
  assert.equal(entry.method, 'GET');
  assert.equal(entry.path, '/');
  assert.equal(entry.route, '/');
  assert.equal(entry.status, 200);
  assert.equal(entry.request_id, 'req-123');
  assert.equal(entry.service, 'devops-task');
  assert.equal(typeof entry.duration_ms, 'number');
  assert.ok(!Number.isNaN(Date.parse(entry.time)), 'time must be an ISO timestamp');
  await s.close();
});
