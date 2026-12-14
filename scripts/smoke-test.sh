#!/usr/bin/env bash
#
# smoke-test.sh - check from the outside that a deployed app is serving.
#
# Usage: smoke-test.sh <base-url> [expected-version]
#
#   1. GET /health must answer 200 with {"status":"ok"} (retried while the
#      new container starts)
#   2. GET / must answer 200 with status "running" and, if given, exactly
#      the expected version: proof that the new build is the one answering,
#      not the old one
#
# Exit code 0 when both pass, 1 otherwise.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $(basename "$0") <base-url> [expected-version]" >&2
  exit 2
fi
base_url="${1%/}"
expected_version="${2:-}"
attempts="${SMOKE_ATTEMPTS:-20}"
delay="${SMOKE_DELAY_SECONDS:-3}"

for ((i = 1; i <= attempts; i++)); do
  if body="$(curl -fsS -m 5 "${base_url}/health" 2> /dev/null)" &&
    [[ "$(jq -r '.status' <<< "$body" 2> /dev/null)" == "ok" ]]; then
    echo "health: ok (attempt ${i})"
    break
  fi
  if ((i == attempts)); then
    echo "FAIL: ${base_url}/health did not report ok after ${attempts} attempts" >&2
    exit 1
  fi
  sleep "$delay"
done

body="$(curl -fsS -m 5 "${base_url}/")" || {
  echo "FAIL: GET ${base_url}/ failed" >&2
  exit 1
}
echo "root:   ${body}"

status="$(jq -r '.status' <<< "$body")"
version="$(jq -r '.version' <<< "$body")"
if [[ "$status" != "running" ]]; then
  echo "FAIL: status is '${status}', expected 'running'" >&2
  exit 1
fi
if [[ -n "$expected_version" && "$version" != "$expected_version" ]]; then
  echo "FAIL: version is '${version}', expected '${expected_version}'" >&2
  exit 1
fi
echo "smoke test passed"
