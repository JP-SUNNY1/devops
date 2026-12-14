// Entry point: starts the HTTP server and shuts it down gracefully.
import { createApp } from './app.js';
import { loadConfig } from './config.js';
import { createLogger } from './logger.js';

let config;
try {
  config = loadConfig(process.env);
} catch (err) {
  console.error(`fatal: invalid configuration: ${err.message}`);
  process.exit(1);
}

const logger = createLogger(config);
const { app, setDraining } = createApp(config, logger);

const server = app.listen(config.port, () => {
  logger.info(
    {
      addr: `:${config.port}`,
      commit: config.commit,
      log_level: config.logLevel,
      debug_endpoint_enabled: config.debugToken !== '',
    },
    'server started',
  );
});

// Timeouts stop slow or stalled clients from holding connections open.
server.headersTimeout = 5_000;
server.requestTimeout = 10_000;
server.keepAliveTimeout = 60_000;

server.on('error', (err) => {
  logger.error({ err }, 'http server failed');
  process.exit(1);
});

// SIGTERM is what Docker, Kubernetes and systemd send to stop a process;
// SIGINT is Ctrl+C.
let shuttingDown = false;
function shutdown(signal) {
  if (shuttingDown) return;
  shuttingDown = true;
  logger.info({ signal, timeout_ms: config.shutdownTimeoutMs }, 'shutdown signal received, draining');

  // Fail the health check first so new traffic is routed elsewhere.
  setDraining();

  // Never wait longer than the configured timeout. unref() lets the process
  // exit on its own as soon as the server has closed.
  setTimeout(() => {
    logger.error('graceful shutdown timed out, forcing exit');
    process.exit(1);
  }, config.shutdownTimeoutMs).unref();

  // Stop accepting connections and wait for in-flight requests to finish.
  server.close((err) => {
    if (err) {
      logger.error({ err }, 'error while closing the server');
      process.exit(1);
    }
    logger.info('server stopped cleanly');
    process.exit(0);
  });
  // Keep-alive connections with no request in progress would otherwise keep
  // the server open until they time out.
  server.closeIdleConnections();
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
