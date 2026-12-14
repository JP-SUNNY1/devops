#!/usr/bin/env bash
#
# k8s-stack-up.sh - a k3d cluster with the app (installed from the Helm
# chart), kube-prometheus-stack and Tempo.
#
# Usage: scripts/k8s-stack-up.sh
#
# Environment:
#   BIND_ADDRESS   address the two published ports listen on
#                  (default 127.0.0.1; 0.0.0.0 makes them public)
#   APP_PORT       host port of the app's ingress        (default 8090)
#   GRAFANA_PORT   host port of Grafana                  (default 3001)
#   API_PORT       host port of the Kubernetes API, always on 127.0.0.1
#                  (default 6550)
#   APP_IMAGE      image to deploy, e.g. registry/repo:tag. It is pulled and
#                  imported into the cluster. Default: build apps/go.
#
# Idempotent: safe to run again; it upgrades what is already there.
# Requires docker, k3d, kubectl, helm and jq. Needs about 2.5 GB of memory.
#
# This is a separate cluster from the one `make k8s-up` creates. That one
# shows the Kustomize manifests on their own; this one shows the chart with
# monitoring and tracing around it.
set -euo pipefail

readonly CLUSTER="devops-stack"
readonly K3S_IMAGE="rancher/k3s:v1.35.5-k3s1"
readonly KPS_CHART_VERSION="96.2.1"
readonly BIND_ADDRESS="${BIND_ADDRESS:-127.0.0.1}"
readonly APP_PORT="${APP_PORT:-8090}"
readonly GRAFANA_PORT="${GRAFANA_PORT:-3001}"
readonly API_PORT="${API_PORT:-6550}"

cd "$(dirname "$0")/.."
version="$(cat VERSION)"

log() { printf '\n==> %s\n' "$*"; }

for tool in docker k3d kubectl helm jq; do
  command -v "$tool" > /dev/null || { echo "error: ${tool} is not installed" >&2; exit 1; }
done

# --- cluster ------------------------------------------------------------------
if k3d cluster list "$CLUSTER" > /dev/null 2>&1; then
  log "cluster ${CLUSTER} already exists"
else
  log "creating cluster ${CLUSTER} (1 server, 2 agents)"
  # Two ports reach the cluster from outside, both through k3d's load
  # balancer: the ingress controller (port 80 inside) and Grafana (3000).
  # The Kubernetes API is published on this machine only. Without
  # --api-port k3d publishes it on every address, on a random port.
  k3d cluster create "$CLUSTER" \
    --image "$K3S_IMAGE" \
    --servers 1 --agents 2 \
    --api-port "127.0.0.1:${API_PORT}" \
    --port "${BIND_ADDRESS}:${APP_PORT}:80@loadbalancer" \
    --port "${BIND_ADDRESS}:${GRAFANA_PORT}:3000@loadbalancer" \
    --wait --timeout 180s
fi
kubectl config use-context "k3d-${CLUSTER}" > /dev/null

# --- application image ----------------------------------------------------------
if [[ -n "${APP_IMAGE:-}" ]]; then
  log "pulling ${APP_IMAGE}"
  docker pull --quiet "$APP_IMAGE" > /dev/null
  image="$APP_IMAGE"
else
  log "building the image from apps/go"
  docker build --quiet \
    --build-arg VERSION="$version" \
    --build-arg COMMIT="$(git rev-parse --short HEAD 2> /dev/null || echo local)" \
    -t "devops-task-go:${version}" apps/go > /dev/null
  # The tag carries the first characters of the image id. A rebuild with
  # different content therefore gets a different tag, and Helm rolls the
  # pods; with a fixed tag the cluster would keep running the old build.
  image_id="$(docker image inspect --format '{{.Id}}' "devops-task-go:${version}")"
  image="devops-task-go:${version}-${image_id:7:8}"
  docker tag "devops-task-go:${version}" "$image"
fi
log "importing ${image} into the cluster nodes"
k3d image import "$image" --cluster "$CLUSTER" > /dev/null
readonly IMAGE_REPOSITORY="${image%:*}"
readonly IMAGE_TAG="${image##*:}"

# --- monitoring: Prometheus, Grafana, exporters ---------------------------------
log "installing kube-prometheus-stack ${KPS_CHART_VERSION}"
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f - > /dev/null
# Grafana's admin password is generated once and lives only in the cluster.
if ! kubectl -n monitoring get secret grafana-admin > /dev/null 2>&1; then
  kubectl -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -base64 24)" > /dev/null
fi
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts > /dev/null 2>&1 || true
helm repo update prometheus-community > /dev/null
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --version "$KPS_CHART_VERSION" \
  --namespace monitoring \
  --values k8s/monitoring/kube-prometheus-stack-values.yaml \
  --wait --timeout 10m > /dev/null
# Prometheus itself is created by the operator after the chart is installed,
# so Helm's --wait does not cover it.
log "waiting for Prometheus"
for _ in $(seq 1 60); do
  kubectl -n monitoring get statefulset prometheus-monitoring-kube-prometheus-prometheus > /dev/null 2>&1 && break
  sleep 5
done
kubectl -n monitoring rollout status statefulset/prometheus-monitoring-kube-prometheus-prometheus --timeout=10m

# --- traces ---------------------------------------------------------------------
log "installing Tempo and the application's alert rules and dashboard"
kubectl apply -f k8s/monitoring/tempo.yaml > /dev/null
kubectl apply -f k8s/monitoring/prometheusrule.yaml > /dev/null
kubectl -n monitoring rollout status statefulset/tempo --timeout=180s

# The dashboard is derived from the Compose stack's (see dashboard.jq) and
# loaded by Grafana's sidecar, which watches for this label.
dashboard="$(mktemp)"
jq -f k8s/monitoring/dashboard.jq observability/grafana/dashboards/application.json > "$dashboard"
kubectl -n monitoring create configmap dashboard-devops-task \
  --from-file=application.json="$dashboard" \
  --dry-run=client -o yaml |
  kubectl label --local -f - grafana_dashboard=1 -o yaml |
  kubectl apply --server-side -f - > /dev/null
rm -f "$dashboard"

# --- application, from the Helm chart ---------------------------------------------
log "installing the application from charts/devops-task"
# The namespace enforces the `restricted` Pod Security Standard. Helm does
# not label namespaces, so it is created from the same manifest Kustomize uses.
kubectl apply -f k8s/base/namespace.yaml > /dev/null
if ! kubectl -n devops-task get secret app-secrets > /dev/null 2>&1; then
  kubectl -n devops-task create secret generic app-secrets \
    --from-literal=debug-token="$(openssl rand -hex 16)" > /dev/null
fi
helm upgrade --install devops-task charts/devops-task \
  --namespace devops-task \
  --set image.repository="$IMAGE_REPOSITORY" \
  --set image.tag="$IMAGE_TAG" \
  --set ingress.host="" \
  --set serviceMonitor.enabled=true \
  --set tracing.endpoint=http://tempo.monitoring.svc:4318 \
  --rollback-on-failure --wait --timeout 3m > /dev/null

log "waiting for the ingress controller"
for _ in $(seq 1 60); do
  if curl -fsS -m 2 "http://127.0.0.1:${APP_PORT}/health" > /dev/null 2>&1; then
    break
  fi
  sleep 2
done

log "ready"
kubectl -n devops-task get deploy,pods,svc,ingress,hpa -o wide
helm list --all-namespaces
host="$BIND_ADDRESS"
[[ "$host" == "0.0.0.0" ]] && host="<this machine's address>"
cat << EOF

App:      http://${host}:${APP_PORT}/
Grafana:  http://${host}:${GRAFANA_PORT}/   (user: admin)
Password: kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d

Dashboards: "Application (Kubernetes)", plus the ones the chart ships.
Traces:     Explore, data source Tempo, query {resource.service.name="devops-task"}
EOF
