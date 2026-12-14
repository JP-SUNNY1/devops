// Reads every runtime setting from environment variables (twelve-factor
// style) and validates it once at startup, so a bad value fails fast with a
// clear message instead of misbehaving later.

const LOG_LEVELS = ['debug', 'info', 'warn', 'error'];
const ENVIRONMENT_PATTERN = /^[a-z0-9][a-z0-9_-]{0,31}$/;
const DURATION_PATTERN = /^(\d+)(ms|s|m)$/;
const DURATION_UNITS = { ms: 1, s: 1000, m: 60_000 };

/**
 * Builds the configuration from an environment object (pass process.env in
 * production). Taking it as a parameter keeps this testable without touching
 * the real environment.
 *
 * @param {Record<string, string | undefined>} env
 */
export function loadConfig(env = process.env) {
  const config = {
    port: 8080,
    logLevel: 'info',
    environment: 'development',
    shutdownTimeoutMs: 10_000,
    // Non-empty enables the fault-injection endpoint; callers must send it
    // in the X-Debug-Token header. It is a secret.
    debugToken: env.DEBUG_TOKEN ?? '',
    // Stamped into the image at build time (see the Dockerfile).
    version: env.APP_VERSION || 'dev',
    commit: env.APP_COMMIT || 'unknown',
  };

  if (env.PORT) {
    const port = Number(env.PORT);
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
      throw new Error(`PORT must be a number between 1 and 65535, got "${env.PORT}"`);
    }
    config.port = port;
  }

  if (env.LOG_LEVEL) {
    const level = env.LOG_LEVEL.toLowerCase() === 'warning' ? 'warn' : env.LOG_LEVEL.toLowerCase();
    if (!LOG_LEVELS.includes(level)) {
      throw new Error(`LOG_LEVEL must be one of ${LOG_LEVELS.join(', ')}, got "${env.LOG_LEVEL}"`);
    }
    config.logLevel = level;
  }

  if (env.APP_ENV) {
    if (!ENVIRONMENT_PATTERN.test(env.APP_ENV)) {
      throw new Error(`APP_ENV must match ${ENVIRONMENT_PATTERN}, got "${env.APP_ENV}"`);
    }
    config.environment = env.APP_ENV;
  }

  if (env.SHUTDOWN_TIMEOUT) {
    const match = DURATION_PATTERN.exec(env.SHUTDOWN_TIMEOUT);
    const ms = match ? Number(match[1]) * DURATION_UNITS[match[2]] : 0;
    if (ms <= 0) {
      throw new Error(`SHUTDOWN_TIMEOUT must be a positive duration such as 10s, got "${env.SHUTDOWN_TIMEOUT}"`);
    }
    config.shutdownTimeoutMs = ms;
  }

  return config;
}
