// Probes this container's own /health endpoint and exits 0 or 1.
// The production image is distroless (no shell, curl or wget), so Docker's
// HEALTHCHECK runs this script with the bundled node binary instead.
const port = process.env.PORT || '8080';

try {
  const res = await fetch(`http://127.0.0.1:${port}/health`, { signal: AbortSignal.timeout(2000) });
  if (!res.ok) {
    console.error(`healthcheck failed: unexpected status ${res.status}`);
    process.exit(1);
  }
} catch (err) {
  console.error(`healthcheck failed: ${err.message}`);
  process.exit(1);
}
