#!/usr/bin/env bash
# Checks a fundamatic commit before prod deploys it.
# Passes when, for each repository in REPOSITORIES,
#   - an image tagged dev-<commit> exists, so dev ran it, and
#   - that image's migration label lists every migration
#     of the image tagged latest-prod, the release prod last deployed,
#     so deploying it drops no migration prod's database ran.
# fundamatic's Deploy App and Deploy Vault workflows write the label
# com.fundamatic.migrations when they build an image,
# and their Deploy Dev job tags dev-<commit> once dev runs both images.
#
# Usage: release-check.sh <full commit SHA>
# Reads REGISTRY_ID and REPOSITORIES, and GITHUB_STEP_SUMMARY when set.
# Each failure goes to the summary and, as an annotation, to the pull request.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <full commit SHA>" >&2
  exit 2
fi
commit=$1
label=com.fundamatic.migrations
summary=${GITHUB_STEP_SUMMARY:-/dev/stdout}
failed=0

fail() {
  echo "- **$1:** $2" >> "$summary"
  echo "::error title=Release check::$1: $2"
  failed=1
}

# Prints the image's migration label, or nothing when it has none.
# Fails when ECR cannot be read.
migrations() { # <repository> <tag>
  local manifest digest config url
  manifest=$(aws ecr batch-get-image --registry-id "$REGISTRY_ID" --repository-name "$1" \
    --image-ids imageTag="$2" --query 'images[0].imageManifest' --output text) || return 1
  [[ "$manifest" == None ]] && return 0
  # An image pushed from a containerd image store is an index
  # beside an attestation, so follow it to the image's own manifest.
  if [[ "$(jq -r .mediaType <<< "$manifest")" == application/vnd.oci.image.index.v1+json ]]; then
    digest=$(jq -r '[.manifests[] | select(.platform.os != "unknown")][0].digest' <<< "$manifest")
    manifest=$(aws ecr batch-get-image --registry-id "$REGISTRY_ID" --repository-name "$1" \
      --image-ids imageDigest="$digest" --query 'images[0].imageManifest' --output text)
  fi
  config=$(jq -r .config.digest <<< "$manifest")
  url=$(aws ecr get-download-url-for-layer --registry-id "$REGISTRY_ID" --repository-name "$1" \
    --layer-digest "$config" --query downloadUrl --output text)
  curl -fsS "$url" | jq -r --arg label "$label" '.config.Labels[$label] // empty'
}

if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  fail release "\`$commit\` is not a full commit SHA"
  exit 1
fi
echo "### Release check: \`$commit\`" >> "$summary"

for repository in $REPOSITORIES; do
  if ! err=$(aws ecr describe-images --registry-id "$REGISTRY_ID" --repository-name "$repository" \
      --image-ids imageTag="dev-$commit" 2>&1 > /dev/null); then
    if [[ "$err" == *ImageNotFoundException* ]]; then
      fail "$repository" "no \`dev-$commit\` image: dev never ran this commit, or its image expired"
    else
      fail "$repository" "could not read ECR: $err"
    fi
    continue
  fi
  if ! new=$(migrations "$repository" "dev-$commit") || ! prod=$(migrations "$repository" latest-prod); then
    fail "$repository" "could not read an image's migration label from ECR"
    continue
  fi
  if [[ -z "$new" || -z "$prod" ]]; then
    fail "$repository" "an image records no migrations, so a rollback across one cannot be ruled out"
    continue
  fi
  missing=$(comm -13 <(LC_ALL=C sort <<< "$new") <(LC_ALL=C sort <<< "$prod"))
  if [[ -n "$missing" ]]; then
    fail "$repository" "prod's release has migrations this commit lacks: $(paste -sd, - <<< "$missing")"
  fi
done

if [[ "$failed" == 0 ]]; then
  echo "- **Passed:** dev ran both images, and neither lacks a migration prod's release has." >> "$summary"
fi
exit "$failed"
