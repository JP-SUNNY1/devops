#!/usr/bin/env bash
#
# assume-role-emulator.sh - exchange the job's GitHub OIDC token for
# short-lived AWS credentials, against the AWS emulator.
#
# EMULATOR ONLY. With a real AWS account the workflow uses the
# aws-actions/configure-aws-credentials action, which performs this same
# exchange against the real AWS STS. It cannot be pointed at an emulator, so
# the two API calls are made here by hand:
#
#   1. ask GitHub for an OIDC token that describes this job
#      (repository, branch or environment, run id), audience sts.amazonaws.com
#   2. STS AssumeRoleWithWebIdentity: trade that token for temporary keys
#
# Honest limitation: real STS verifies the token's signature and checks it
# against the role's trust policy. The emulator accepts any token. The flow
# and the absence of stored keys are the same; the enforcement is not.
#
# Environment:
#   AWS_ENDPOINT_URL  emulator API address
#   AWS_REGION        region
#   AWS_ROLE_ARN      role to assume
#   ACTIONS_ID_TOKEN_REQUEST_URL / _TOKEN   provided by GitHub when the job
#                     has `permissions: id-token: write`
set -euo pipefail

: "${AWS_ENDPOINT_URL:?AWS_ENDPOINT_URL is not set}"
: "${AWS_REGION:?AWS_REGION is not set}"
: "${AWS_ROLE_ARN:?AWS_ROLE_ARN is not set}"
: "${ACTIONS_ID_TOKEN_REQUEST_URL:?the job needs 'permissions: id-token: write'}"
: "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?the job needs 'permissions: id-token: write'}"

oidc_token="$(curl -fsS \
  -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
  "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=sts.amazonaws.com" | jq -er '.value')"
echo "::add-mask::${oidc_token}"

# AssumeRoleWithWebIdentity is the one STS call that is not signed: the
# token is the proof of identity. No AWS keys exist at this point.
read -r access_key secret_key session_token < <(
  aws sts assume-role-with-web-identity \
    --no-sign-request \
    --endpoint-url "$AWS_ENDPOINT_URL" \
    --region "$AWS_REGION" \
    --role-arn "$AWS_ROLE_ARN" \
    --role-session-name "github-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}" \
    --web-identity-token "$oidc_token" \
    --duration-seconds 900 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text
)
[[ -n "$access_key" && -n "$secret_key" && -n "$session_token" ]] || {
  echo "error: STS did not return credentials" >&2
  exit 1
}

# Keep the values out of the job log, then hand them to the following steps.
echo "::add-mask::${access_key}"
echo "::add-mask::${secret_key}"
echo "::add-mask::${session_token}"
{
  echo "AWS_ACCESS_KEY_ID=${access_key}"
  echo "AWS_SECRET_ACCESS_KEY=${secret_key}"
  echo "AWS_SESSION_TOKEN=${session_token}"
  echo "AWS_ENDPOINT_URL=${AWS_ENDPOINT_URL}"
  echo "AWS_REGION=${AWS_REGION}"
  echo "AWS_DEFAULT_REGION=${AWS_REGION}"
} >> "$GITHUB_ENV"

echo "assumed ${AWS_ROLE_ARN} for 15 minutes"
