import pino from 'pino';

/**
 * One JSON object per line on stdout, with the same field names as the Go
 * service (time, level, msg, service, environment, version) so a single log
 * pipeline can parse both.
 */
export function createLogger(config, destination = pino.destination(1)) {
  return pino(
    {
      level: config.logLevel,
      messageKey: 'msg',
      // pino's default is a numeric level and an epoch timestamp.
      formatters: { level: (label) => ({ level: label.toUpperCase() }) },
      timestamp: () => `,"time":"${new Date().toISOString()}"`,
      base: { service: 'devops-task', environment: config.environment, version: config.version },
    },
    destination,
  );
}
