#!/usr/bin/env bash
#
# verify-image.sh - check that an image was signed by this repository's
# release workflow.
#
# Usage: verify-image.sh <image reference>      (repo:tag or repo@sha256:...)
#
# Passes only if the image carries a Cosign signature whose certificate was
# issued to the release workflow of this repository, on the release branch,
# by GitHub's OIDC issuer. An image built anywhere else, or by any other
# workflow, fails.
#
# Environment:
#   GITHUB_REPOSITORY    owner/name (set by GitHub Actions)
#   SIGNER_WORKFLOW      workflow file that signs (default release.yml)
#   SIGNER_REF           ref it must have run on  (default refs/heads/main)
#   COSIGN_ALLOW_HTTP    true only for the emulator, whose registry speaks
#                        plain HTTP on localhost. Never needed for real ECR.
#
# Exit code 0 when the signature is valid, non-zero otherwise.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $(basename "$0") <image reference>" >&2
  exit 2
fi
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"

identity="https://github.com/${GITHUB_REPOSITORY}/.github/workflows/${SIGNER_WORKFLOW:-release.yml}@${SIGNER_REF:-refs/heads/main}"

cosign verify \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "$identity" \
  --allow-http-registry="${COSIGN_ALLOW_HTTP:-false}" \
  "$1"
