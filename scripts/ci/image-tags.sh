#!/usr/bin/env bash
#
# image-tags.sh - decide how the image built from this commit is tagged.
#
# Every build gets two kinds of tag, never `latest`:
#
#   sha-<7 chars>   always. Unique per commit, so it says exactly which code
#                   is inside. This is the tag that gets deployed.
#   <VERSION>       the semantic version from the VERSION file, the first
#                   time a commit with that version is built. Repository tags
#                   are immutable, so a version can be published only once;
#                   bumping VERSION is what creates a new release.
#
# The version the app reports is <VERSION> for a release build and
# <VERSION>+<sha> (semver build metadata) for every other build, so two
# different builds never claim to be the same version.
#
# Environment:
#   PUSH_ENABLED     "true" to look up the registry; anything else produces
#                    local tags only (used when no registry is configured)
#   ECR_REPOSITORY   repository name, for example devops-task/go
#   GITHUB_SHA       commit being built
#   GITHUB_OUTPUT    file the results are written to (set by GitHub Actions)
#
# Outputs: repository, tags, deploy_tag, app_version, release, already_published
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
version="$(tr -d '[:space:]' < "${root}/VERSION")"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: VERSION must be MAJOR.MINOR.PATCH, got '${version}'" >&2
  exit 1
fi

: "${GITHUB_SHA:?GITHUB_SHA is not set}"
sha_tag="sha-${GITHUB_SHA:0:7}"
out="${GITHUB_OUTPUT:-/dev/stdout}"

tag_exists() {
  aws ecr describe-images --repository-name "$ECR_REPOSITORY" \
    --image-ids "imageTag=$1" > /dev/null 2>&1
}

release=false
already_published=false
if [[ "${PUSH_ENABLED:-false}" == "true" ]]; then
  : "${ECR_REPOSITORY:?ECR_REPOSITORY is not set}"
  # Works for real ECR (<account>.dkr.ecr.<region>.amazonaws.com/<name>) and
  # for the emulator (localhost:4566/<account>/<region>/<name>) alike.
  repository="$(aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" \
    --query 'repositories[0].repositoryUri' --output text)"
  if tag_exists "$sha_tag"; then
    # A re-run of a commit that was already built: nothing to push.
    already_published=true
  fi
  if ! tag_exists "$version"; then
    release=true
  fi
else
  repository="devops-task-go"
  release=true
fi

tags="${repository}:${sha_tag}"
app_version="${version}+${GITHUB_SHA:0:7}"
if [[ "$release" == true ]]; then
  tags+=$'\n'"${repository}:${version}"
  app_version="$version"
fi

{
  echo "repository=${repository}"
  echo "deploy_tag=${sha_tag}"
  echo "app_version=${app_version}"
  echo "release=${release}"
  echo "already_published=${already_published}"
  echo "tags<<TAGS_EOF"
  echo "$tags"
  echo "TAGS_EOF"
} >> "$out"

echo "image:    ${repository}"
echo "tags:     ${tags//$'\n'/, }"
echo "version:  ${app_version} (new release: ${release}, already published: ${already_published})"
