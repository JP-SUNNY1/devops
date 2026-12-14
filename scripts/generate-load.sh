#!/usr/bin/env bash
#
# generate-load.sh - send demo traffic to the app so the dashboards have
# something to show.
#
# Usage: generate-load.sh [-u URL] [-d SECONDS] [-r REQUESTS_PER_SECOND]
#                         [-e ERROR_PERCENT] [-s]
#
#   -u URL      base URL of the app            (default http://localhost:8080)
#   -d SECONDS  how long to run                (default 120)
#   -r RATE     requests per second            (default 10)
#   -e PERCENT  share of requests that hit the fault-injection endpoint and
#               return 500                     (default 2)
#   -s          error spike: during the middle third of the run, half of all
#               requests fail
#   -h          show this help
#
# The mix is mostly GET /, a few unknown URLs (404), and deliberate 500s.
# Errors need the fault-injection endpoint, which is only enabled when the
# app runs with DEBUG_TOKEN set. The token is read from the DEBUG_TOKEN
# environment variable or from .env in the repository root.
set -euo pipefail

url="http://localhost:8080"
duration=120
rate=10
error_percent=2
spike=false

usage() { sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'; }

while getopts 'u:d:r:e:sh' opt; do
  case "$opt" in
    u) url="$OPTARG" ;;
    d) duration="$OPTARG" ;;
    r) rate="$OPTARG" ;;
    e) error_percent="$OPTARG" ;;
    s) spike=true ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

for n in "$duration" "$rate" "$error_percent"; do
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "error: -d, -r and -e take whole numbers" >&2; exit 2; }
done
((rate >= 1)) || { echo "error: -r must be at least 1" >&2; exit 2; }

token="${DEBUG_TOKEN:-}"
env_file="$(dirname "$0")/../.env"
if [[ -z "$token" && -f "$env_file" ]]; then
  token="$(sed -n 's/^DEBUG_TOKEN=//p' "$env_file" | tail -n 1)"
fi
if [[ -z "$token" ]]; then
  echo "note: DEBUG_TOKEN is not set, so no 500s will be generated (only 200s and 404s)" >&2
fi

interval="$(awk -v r="$rate" 'BEGIN { printf "%.4f", 1 / r }')"
end=$((SECONDS + duration))
spike_start=$((SECONDS + duration / 3))
spike_end=$((SECONDS + 2 * duration / 3))
sent=0 errors=0 not_found=0

echo "sending ~${rate} req/s to ${url} for ${duration}s (errors: ${error_percent}%, spike: ${spike})"
while ((SECONDS < end)); do
  current_error_percent="$error_percent"
  if [[ "$spike" == true ]] && ((SECONDS >= spike_start && SECONDS < spike_end)); then
    current_error_percent=50
  fi

  roll=$((RANDOM % 100))
  if [[ -n "$token" ]] && ((roll < current_error_percent)); then
    curl -s -o /dev/null -m 2 -H "X-Debug-Token: ${token}" "${url}/debug/fail" || true
    errors=$((errors + 1))
  elif ((roll >= 97)); then
    curl -s -o /dev/null -m 2 "${url}/page-$((RANDOM % 1000))" || true
    not_found=$((not_found + 1))
  else
    curl -s -o /dev/null -m 2 "${url}/" || true
  fi
  sent=$((sent + 1))
  sleep "$interval"
done

echo "done: ${sent} requests (${errors} deliberate 500s, ${not_found} 404s)"
