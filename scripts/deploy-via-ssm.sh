#!/usr/bin/env bash
#
# deploy-via-ssm.sh - release an image tag to an environment's EC2 instance
# through AWS Systems Manager Run Command, and report the outcome.
#
# Usage: deploy-via-ssm.sh <environment> <image-tag>
#        deploy-via-ssm.sh <environment> --rollback
#
# --rollback releases the tag that was running before the current one.
#
# The instance is found by its tags, so no instance id or IP address is
# configured anywhere. The actual release logic (pre-flight, swap, smoke
# test, rollback) is /usr/local/bin/app-deploy on the instance; this script
# only triggers it and waits.
#
# Exit codes (same meaning as app-deploy):
#   0  released and healthy
#   1  release failed, the previous version is running again
#   2  release failed and nothing healthy is running, or the command could
#      not be delivered
#
# Used by the CD workflow and by `make deploy`. Needs AWS credentials in the
# environment. Set AWS_CLI to override the aws command (for example a
# containerised CLI).
set -euo pipefail

readonly PROJECT="${PROJECT:-devops-task}"
readonly WAIT_SECONDS="${WAIT_SECONDS:-300}"

usage() {
  echo "usage: $(basename "$0") <staging|production> <image-tag>|--rollback" >&2
  exit 2
}

[[ $# -eq 2 ]] || usage
readonly ENVIRONMENT="$1" TAG="$2"

[[ "$ENVIRONMENT" == "staging" || "$ENVIRONMENT" == "production" ]] || usage

# The tag ends up inside a shell command on the instance, so it must look
# like a container tag and nothing else.
if [[ "$TAG" != "--rollback" && ! "$TAG" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  echo "error: '${TAG}' is not a valid image tag" >&2
  exit 2
fi

if [[ "$TAG" == "--rollback" ]]; then
  readonly ACTION="rollback"
else
  readonly ACTION="release of ${TAG}"
fi

read -r -a aws_cli <<< "${AWS_CLI:-aws}"
aws_() { "${aws_cli[@]}" "$@"; }

log() { printf '[ssm-deploy] %s\n' "$*"; }

instance_id="$(aws_ ec2 describe-instances \
  --filters "Name=tag:Project,Values=${PROJECT}" \
            "Name=tag:Environment,Values=${ENVIRONMENT}" \
            "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId | [0]' --output text)"

if [[ -z "$instance_id" || "$instance_id" == "None" ]]; then
  log "no running instance tagged Project=${PROJECT}, Environment=${ENVIRONMENT}"
  exit 2
fi
log "target instance: ${instance_id} (${ENVIRONMENT})"

command_id="$(aws_ ssm send-command \
  --instance-ids "$instance_id" \
  --document-name AWS-RunShellScript \
  --comment "${ACTION} on ${ENVIRONMENT}" \
  --parameters "commands=[\"/usr/local/bin/app-deploy ${TAG}\"],executionTimeout=[\"${WAIT_SECONDS}\"]" \
  --query 'Command.CommandId' --output text)"
log "command id: ${command_id}"

status="Pending"
deadline=$((SECONDS + WAIT_SECONDS + 30))
while ((SECONDS < deadline)); do
  # The invocation can take a moment to appear after send-command returns.
  status="$(aws_ ssm get-command-invocation --command-id "$command_id" --instance-id "$instance_id" \
    --query 'Status' --output text 2> /dev/null || echo 'Pending')"
  case "$status" in
    Pending | InProgress | Delayed) sleep 3 ;;
    *) break ;;
  esac
done

echo "----- output from ${instance_id} -----"
aws_ ssm get-command-invocation --command-id "$command_id" --instance-id "$instance_id" \
  --query 'StandardOutputContent' --output text || true
stderr="$(aws_ ssm get-command-invocation --command-id "$command_id" --instance-id "$instance_id" \
  --query 'StandardErrorContent' --output text || true)"
if [[ -n "$stderr" && "$stderr" != "None" ]]; then
  echo "----- stderr -----"
  echo "$stderr"
fi
echo "--------------------------------------"

response_code="$(aws_ ssm get-command-invocation --command-id "$command_id" --instance-id "$instance_id" \
  --query 'ResponseCode' --output text 2> /dev/null || echo '-1')"
log "status=${status} exit_code=${response_code}"

case "${status}/${response_code}" in
  Success/0)
    log "${ACTION} succeeded"
    exit 0
    ;;
  Failed/1)
    log "${ACTION} FAILED; the previous version was kept or restored"
    exit 1
    ;;
  *)
    log "${ACTION} FAILED and the service may be down (status ${status})"
    exit 2
    ;;
esac
