#!/usr/bin/env bash
#
# sign-image.sh - sign a pushed image with Cosign, keyless.
#
# Usage: sign-image.sh <tag>
#
# "Keyless" means there is no signing key to store or leak. The job's GitHub
# OIDC token is exchanged at Sigstore's certificate authority for a
# certificate that is valid for a few minutes and names this workflow. The
# signature is stored in the registry next to the image and recorded in
# Sigstore's public transparency log.
#
# What is signed is the image DIGEST that <tag> points to, not the tag: a
# digest cannot be moved. For a multi-arch image that is the digest of the
# index, which lists every platform image by its own digest, so one
# signature covers all of them.
#
# The script is idempotent: an image that already carries a valid signature
# is left alone. That matters because the repository's tags are immutable
# and a second signature on the same digest would be refused.
#
# Environment:
#   ECR_REPOSITORY   repository name, e.g. devops-task/go
#   plus what verify-image.sh reads
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $(basename "$0") <tag>" >&2
  exit 2
fi
tag="$1"
: "${ECR_REPOSITORY:?ECR_REPOSITORY is not set}"
here="$(cd "$(dirname "$0")" && pwd)"

repository="$(aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" \
  --query 'repositories[0].repositoryUri' --output text)"
digest="$(aws ecr describe-images --repository-name "$ECR_REPOSITORY" \
  --image-ids "imageTag=${tag}" --query 'imageDetails[0].imageDigest' --output text)"
if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "error: no digest found for ${ECR_REPOSITORY}:${tag}" >&2
  exit 1
fi
image="${repository}@${digest}"

if "${here}/verify-image.sh" "$image" > /dev/null 2>&1; then
  echo "already signed: ${tag} (${digest})"
  exit 0
fi

echo "signing ${tag} (${digest})"
cosign sign --yes --allow-http-registry="${COSIGN_ALLOW_HTTP:-false}" "$image"

# Prove it: the signature just written must verify the way a deployment
# will verify it.
"${here}/verify-image.sh" "$image" > /dev/null
echo "signed and verified: ${tag} (${digest})"
