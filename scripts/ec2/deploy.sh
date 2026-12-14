#!/usr/bin/env bash
#
# deploy.sh - release one image tag on this host, with automatic rollback.
#
# Usage: app-deploy <image-tag>          (for example: app-deploy sha-3f2a9c1)
#        app-deploy --rollback           (release the previously running tag again)
#
# Steps:
#   1. log in to ECR with the instance role and pull the new image
#   2. pre-flight: start the new image next to the running one and wait for
#      it to report healthy; if it never does, stop here and leave the
#      current version untouched
#   3. swap: replace the running container with the new image
#   4. smoke test GET /health; on failure, start the previous image again
#
# Exit codes:
#   0  the new version is running and healthy
#   1  the release failed and the previous version is running again
#   2  the release failed and there is no healthy version running
#
# Run by EC2 user data on first boot and by the CD pipeline through AWS
# Systems Manager Run Command. Installed as /usr/local/bin/app-deploy.
set -euo pipefail

readonly CONTAINER="app"
readonly CANDIDATE="app-candidate"
readonly STATE_DIR="/var/lib/devops-task"
readonly HEALTH_TIMEOUT_SECONDS=60

log() { printf '[deploy] %s\n' "$*"; }

if [[ $# -ne 1 || -z "$1" ]]; then
  echo "usage: $(basename "$0") <image-tag> | --rollback" >&2
  exit 2
fi

if [[ "$1" == "--rollback" ]]; then
  # A rollback is an ordinary release of the tag that ran before the current
  # one, so it goes through the same pre-flight and smoke test.
  if [[ ! -s "${STATE_DIR}/previous_image" ]]; then
    log "DEPLOY_RESULT=failed (no previous release is recorded on this host)"
    exit 2
  fi
  previous_recorded="$(< "${STATE_DIR}/previous_image")"
  readonly TAG="${previous_recorded##*:}"
  log "rollback requested: releasing ${TAG} again"
else
  readonly TAG="$1"
fi

# Settings written by Terraform (see terraform/app/templates/user_data.sh.tftpl).
# shellcheck source=/dev/null
source /etc/devops-task/app.env

# --- where the image lives and where logs go ---------------------------------
log_endpoint=()
if [[ -n "${AWS_ENDPOINT_URL:-}" ]]; then
  # EMULATOR ONLY. Floci serves ECR on its own API address using a
  # path-style repository name, and CloudWatch Logs on that same address.
  registry="${AWS_ENDPOINT_URL#*://}"
  repository="${registry}/${ECR_REGISTRY_ID}/${AWS_REGION}/${ECR_REPOSITORY}"
  log_endpoint=(--log-opt "awslogs-endpoint=${AWS_ENDPOINT_URL}")
else
  registry="${ECR_REGISTRY_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  repository="${registry}/${ECR_REPOSITORY}"
fi
readonly IMAGE="${repository}:${TAG}"

# The instance id names the CloudWatch log stream. IMDSv2: fetch a session
# token first, then use it for the metadata request.
imds_token="$(curl -fsS -m 5 -X PUT 'http://169.254.169.254/latest/api/token' \
  -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' || true)"
instance_id="$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: ${imds_token}" \
  'http://169.254.169.254/latest/meta-data/instance-id' || true)"
readonly INSTANCE_ID="${instance_id:-$(hostname)}"

# --- helpers -------------------------------------------------------------------

# run_app <container-name> <image> [extra docker run arguments...]
# Starts the service with the same hardening as docker-compose.yml.
run_app() {
  local name="$1" image="$2"
  shift 2
  docker run --detach --name "$name" \
    --read-only \
    --cap-drop ALL \
    --security-opt no-new-privileges \
    --memory 256m --cpus 0.5 --pids-limit 100 \
    --env PORT="${APP_PORT}" \
    --env APP_ENV="${APP_ENV}" \
    --env LOG_LEVEL="${LOG_LEVEL}" \
    "$@" "$image" > /dev/null
}

# run_service <image>: the real, long-running container. It publishes the
# port, restarts on failure and reboot, and ships logs to CloudWatch using
# the instance role (no access keys anywhere).
run_service() {
  run_app "$CONTAINER" "$1" \
    --restart unless-stopped \
    --publish "${APP_PORT}:${APP_PORT}" \
    --log-driver awslogs \
    --log-opt "awslogs-region=${AWS_REGION}" \
    --log-opt "awslogs-group=${LOG_GROUP}" \
    --log-opt "awslogs-stream=${INSTANCE_ID}" \
    "${log_endpoint[@]}"
}

# wait_healthy <container-name>: waits until Docker's HEALTHCHECK (defined in
# the image) reports healthy. Fails fast if the container exits.
wait_healthy() {
  local name="$1" status
  for _ in $(seq 1 "$HEALTH_TIMEOUT_SECONDS"); do
    status="$(docker inspect --format '{{.State.Status}}/{{.State.Health.Status}}' "$name" 2> /dev/null || echo 'missing/none')"
    case "$status" in
      running/healthy) return 0 ;;
      exited/* | dead/* | missing/*)
        log "container ${name} is not running (${status})"
        return 1
        ;;
    esac
    sleep 1
  done
  log "container ${name} did not become healthy within ${HEALTH_TIMEOUT_SECONDS}s"
  return 1
}

# smoke_test: the request a real client would make, through the published port.
smoke_test() {
  curl -fsS -m 5 --retry 5 --retry-delay 1 --retry-all-errors \
    "http://127.0.0.1:${APP_PORT}/health" > /dev/null
}

stop_container() {
  # 15s lets the app finish in-flight requests (its own timeout is 10s).
  docker stop --time 15 "$1" > /dev/null 2>&1 || true
  docker rm --force "$1" > /dev/null 2>&1 || true
}

# --- 1. pull -------------------------------------------------------------------
install -d -m 0755 "$STATE_DIR"
previous_image="$(docker inspect --format '{{.Config.Image}}' "$CONTAINER" 2> /dev/null || true)"
log "requested image: ${IMAGE}"
log "currently running: ${previous_image:-none}"

# A fresh token on every deploy: ECR tokens expire after 12 hours.
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$registry" > /dev/null 2>&1
if ! docker pull --quiet "$IMAGE" > /dev/null; then
  log "DEPLOY_RESULT=rejected (cannot pull ${IMAGE}; still running ${previous_image:-nothing})"
  [[ -n "$previous_image" ]] && exit 1
  exit 2
fi
log "image pulled"

# --- 2. pre-flight ---------------------------------------------------------------
# The candidate publishes no port and uses local logging, so it cannot
# receive traffic and its output can be printed if it fails.
stop_container "$CANDIDATE"
run_app "$CANDIDATE" "$IMAGE"
if ! wait_healthy "$CANDIDATE"; then
  log "pre-flight FAILED: the new image never became healthy; last log lines:"
  docker logs --tail 20 "$CANDIDATE" 2>&1 | sed 's/^/[candidate] /' || true
  stop_container "$CANDIDATE"
  log "DEPLOY_RESULT=rejected (still running ${previous_image:-nothing})"
  # Nothing was changed. This is exit 1 only if a version is still serving.
  [[ -n "$previous_image" ]] && exit 1
  exit 2
fi
stop_container "$CANDIDATE"
log "pre-flight passed"

# --- 3. swap -----------------------------------------------------------------------
stop_container "$CONTAINER"
run_service "$IMAGE"

# --- 4. smoke test, roll back on failure -----------------------------------------
if wait_healthy "$CONTAINER" && smoke_test; then
  printf '%s\n' "$IMAGE" > "${STATE_DIR}/current_image"
  [[ -n "$previous_image" ]] && printf '%s\n' "$previous_image" > "${STATE_DIR}/previous_image"
  printf '%s deployed %s (previous: %s)\n' "$(date -u +%FT%TZ)" "$IMAGE" "${previous_image:-none}" >> "${STATE_DIR}/history.log"
  # Remove dangling (untagged) image layers older than a week. Tagged
  # images, including the previous release, are kept so rollback needs no pull.
  docker image prune --force --filter 'until=168h' > /dev/null 2>&1 || true
  log "DEPLOY_RESULT=success (running ${IMAGE})"
  exit 0
fi

log "smoke test FAILED for ${IMAGE}; last log lines:"
docker logs --tail 20 "$CONTAINER" 2>&1 | sed 's/^/[app] /' || true
stop_container "$CONTAINER"

if [[ -z "$previous_image" ]]; then
  log "DEPLOY_RESULT=failed (no previous version to roll back to)"
  exit 2
fi

log "rolling back to ${previous_image}"
run_service "$previous_image"
if wait_healthy "$CONTAINER" && smoke_test; then
  printf '%s rolled back to %s (failed: %s)\n' "$(date -u +%FT%TZ)" "$previous_image" "$IMAGE" >> "${STATE_DIR}/history.log"
  log "DEPLOY_RESULT=rolled_back (running ${previous_image})"
  exit 1
fi

log "DEPLOY_RESULT=failed (rollback to ${previous_image} is not healthy either)"
exit 2
