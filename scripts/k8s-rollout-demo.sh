#!/usr/bin/env bash
#
# k8s-rollout-demo.sh - prove that a rolling update and a rollback are both
# zero-downtime.
#
# Usage: scripts/k8s-rollout-demo.sh [new-version]      (default: 1.0.1)
#
# While the Deployment is updated to the new image and then rolled back with
# `kubectl rollout undo`, a background loop sends requests through the
# Ingress and records every response. At the end it prints how many requests
# were sent, how many failed and which versions answered.
#
# Run scripts/k8s-up.sh first.
set -euo pipefail

readonly CLUSTER="devops-task"
readonly NAMESPACE="devops-task"
readonly NEW_VERSION="${1:-1.0.1}"
readonly URL="http://127.0.0.1:${INGRESS_PORT:-8088}/"
readonly HOST_HEADER="Host: devops-task.localhost"

cd "$(dirname "$0")/.."
results="$(mktemp)"
trap 'kill "${probe_pid:-}" 2> /dev/null || true; rm -f "$results"' EXIT

run() { printf '\n$ %s\n' "$*"; "$@"; }

# `rollout status` returns as soon as the new pods are ready. The replaced
# pods are still shutting down at that moment (preStop sleep, then SIGTERM)
# and, by design, keep answering until they exit. Wait for them to be gone
# before asking "which version is serving now?", so the answer is not a
# last reply from a pod on its way out.
wait_for_old_pods() {
  local want
  want="$(kubectl -n "$NAMESPACE" get deployment/devops-task -o jsonpath='{.spec.replicas}')"
  for _ in $(seq 1 60); do
    [[ "$(kubectl -n "$NAMESPACE" get pods -l app.kubernetes.io/name=devops-task --no-headers | wc -l)" -le "$want" ]] && return 0
    sleep 1
  done
  echo "warning: old pods are still terminating after 60s" >&2
}

echo "==> building and importing devops-task-go:${NEW_VERSION}"
docker build --quiet --build-arg VERSION="$NEW_VERSION" -t "devops-task-go:${NEW_VERSION}" apps/go > /dev/null
k3d image import "devops-task-go:${NEW_VERSION}" --cluster "$CLUSTER" > /dev/null

# One line per request: "<http status> <version from the response body>".
# A connection error is recorded as status 000.
probe() {
  while true; do
    body="$(curl -s -m 2 -H "$HOST_HEADER" -w '\n%{http_code}' "$URL" || true)"
    status="${body##*$'\n'}"
    version="$(sed -n 's/.*"version":"\([^"]*\)".*/\1/p' <<< "$body")"
    echo "${status:-000} ${version:-none}" >> "$results"
    sleep 0.05
  done
}
probe &
probe_pid=$!
sleep 2

echo "==> rolling update to ${NEW_VERSION}"
run kubectl -n "$NAMESPACE" set image deployment/devops-task "app=devops-task-go:${NEW_VERSION}"
run kubectl -n "$NAMESPACE" annotate deployment/devops-task --overwrite "kubernetes.io/change-cause=update to ${NEW_VERSION}"
run kubectl -n "$NAMESPACE" rollout status deployment/devops-task --timeout=180s
wait_for_old_pods
run curl -s -H "$HOST_HEADER" "$URL"

echo
echo "==> rollback"
run kubectl -n "$NAMESPACE" rollout undo deployment/devops-task
run kubectl -n "$NAMESPACE" annotate deployment/devops-task --overwrite "kubernetes.io/change-cause=rollback from ${NEW_VERSION}"
run kubectl -n "$NAMESPACE" rollout status deployment/devops-task --timeout=180s
wait_for_old_pods
run curl -s -H "$HOST_HEADER" "$URL"

sleep 2
kill "$probe_pid" 2> /dev/null || true
wait "$probe_pid" 2> /dev/null || true

echo
run kubectl -n "$NAMESPACE" rollout history deployment/devops-task

total="$(wc -l < "$results")"
failed="$(grep -vc '^200 ' "$results" || true)"
echo
echo "==> requests sent during the update and the rollback: ${total}"
echo "==> failed requests (anything but HTTP 200):          ${failed}"
echo "==> responses per version:"
awk '{count[$2]++} END {for (v in count) printf "      %-8s %d\n", v, count[v]}' "$results" | sort

if [[ "$failed" -ne 0 ]]; then
  echo "FAIL: the rollout was not zero-downtime" >&2
  exit 1
fi
echo "PASS: zero failed requests"
