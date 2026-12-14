#!/usr/bin/env bash
#
# k8s-up.sh - create a local Kubernetes cluster with k3d and deploy the app.
#
# Usage: scripts/k8s-up.sh
#
# Idempotent: safe to run again. Requires docker, k3d and kubectl.
# k3d runs k3s (a small certified Kubernetes) inside Docker containers. k3s
# ships with the Traefik ingress controller and metrics-server, so Ingress
# and the HorizontalPodAutoscaler work without installing anything else.
set -euo pipefail

readonly CLUSTER="devops-task"
readonly K3S_IMAGE="rancher/k3s:v1.35.5-k3s1"
readonly INGRESS_PORT="${INGRESS_PORT:-8088}"
readonly OVERLAY="k8s/overlays/local"

cd "$(dirname "$0")/.."
version="$(cat VERSION)"
readonly IMAGE="devops-task-go:${version}"

log() { printf '\n==> %s\n' "$*"; }

for tool in docker k3d kubectl; do
  command -v "$tool" > /dev/null || { echo "error: ${tool} is not installed" >&2; exit 1; }
done

if k3d cluster list "$CLUSTER" > /dev/null 2>&1; then
  log "cluster ${CLUSTER} already exists"
else
  log "creating cluster ${CLUSTER} (1 server, 2 agents)"
  # The cluster's load balancer listens on localhost:${INGRESS_PORT} and
  # forwards to Traefik on port 80 inside the cluster.
  k3d cluster create "$CLUSTER" \
    --image "$K3S_IMAGE" \
    --servers 1 --agents 2 \
    --port "127.0.0.1:${INGRESS_PORT}:80@loadbalancer" \
    --wait --timeout 180s
fi
kubectl config use-context "k3d-${CLUSTER}" > /dev/null

log "building ${IMAGE} and importing it into the cluster nodes"
docker build --quiet \
  --build-arg VERSION="$version" \
  --build-arg COMMIT="$(git rev-parse --short HEAD 2> /dev/null || echo local)" \
  -t "$IMAGE" apps/go > /dev/null
k3d image import "$IMAGE" --cluster "$CLUSTER" > /dev/null

# The Secret is generated from a git-ignored file, so no secret value is
# ever committed. Create it with a random token on first run.
if [[ ! -f "${OVERLAY}/secret.env" ]]; then
  log "generating ${OVERLAY}/secret.env (git-ignored)"
  (umask 077 && printf 'debug-token=%s\n' "$(openssl rand -hex 16)" > "${OVERLAY}/secret.env")
fi

log "applying ${OVERLAY}"
kubectl apply -k "$OVERLAY"

log "waiting for the rollout"
kubectl -n devops-task rollout status deployment/devops-task --timeout=180s

log "waiting for the ingress controller"
for _ in $(seq 1 60); do
  if curl -fsS -m 2 -H 'Host: devops-task.localhost' "http://127.0.0.1:${INGRESS_PORT}/health" > /dev/null 2>&1; then
    break
  fi
  sleep 2
done

log "deployed"
kubectl -n devops-task get deploy,pods,svc,ingress,hpa,pdb -o wide
printf '\nTry it:\n  curl http://devops-task.localhost:%s/\n' "$INGRESS_PORT"
printf '  kubectl -n devops-task port-forward svc/devops-task 8089:80   # alternative without ingress\n'
