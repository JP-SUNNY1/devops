import assert from 'node:assert/strict';
import { test } from 'node:test';
import { loadConfig } from '../src/config.js';

test('defaults apply when the environment is empty', () => {
  const cfg = loadConfig({});
  assert.equal(cfg.port, 8080);
  assert.equal(cfg.logLevel, 'info');
  assert.equal(cfg.environment, 'development');
  assert.equal(cfg.shutdownTimeoutMs, 10_000);
  assert.equal(cfg.debugToken, '', 'debug endpoint must be disabled by default');
  assert.equal(cfg.version, 'dev');
});

test('environment variables override the defaults', () => {
  const cfg = loadConfig({
    PORT: '9000',
    LOG_LEVEL: 'DEBUG',
    APP_ENV: 'production',
    SHUTDOWN_TIMEOUT: '25s',
    DEBUG_TOKEN: 's3cret',
    APP_VERSION: '1.2.3',
  });
  assert.equal(cfg.port, 9000);
  assert.equal(cfg.logLevel, 'debug');
  assert.equal(cfg.environment, 'production');
  assert.equal(cfg.shutdownTimeoutMs, 25_000);
  assert.equal(cfg.debugToken, 's3cret');
  assert.equal(cfg.version, '1.2.3');
});

test('invalid values are rejected with an error', () => {
  const cases = {
    'port not a number': { PORT: 'eighty' },
    'port out of range': { PORT: '70000' },
    'port zero': { PORT: '0' },
    'unknown log level': { LOG_LEVEL: 'loud' },
    'bad shutdown timeout': { SHUTDOWN_TIMEOUT: 'soon' },
    'zero shutdown timeout': { SHUTDOWN_TIMEOUT: '0s' },
    'environment with spaces': { APP_ENV: 'my env' },
  };
  for (const [name, env] of Object.entries(cases)) {
    assert.throws(() => loadConfig(env), Error, name);
  }
});
