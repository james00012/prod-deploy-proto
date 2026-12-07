#!/usr/bin/env bash
# release-check.sh <new-commit> <current-commit>
# Passes when dev ran both images of <new-commit>
# and each new image installs every migration the current release's image does.
# REGISTRY_ID and REPOSITORIES ("app vault") come from the environment.
set -euo pipefail
new=$1 current=$2
label=com.fundamatic.migrations
summary=${GITHUB_STEP_SUMMARY:-/dev/stdout}
failed=0

# Each failure goes to the job summary and, as an annotation, to the pull request.
fail() { echo "- **$1:** $2" >>"$summary"; echo "::error title=Release check::$1: $2"; failed=1; }

migrations() { # <repo> <tag>: print the image's migration label, or nothing
  local manifest config url digest
  manifest=$(aws ecr batch-get-image --registry-id "$REGISTRY_ID" --repository-name "$1" \
    --image-ids imageTag="$2" --query 'images[0].imageManifest' --output text) || return 0
  [ "$manifest" = None ] && return 0
  # A push from a containerd image store wraps the image in an index
  # beside an attestation, so follow the index to the image's own manifest.
  if [ "$(jq -r .mediaType <<<"$manifest")" = application/vnd.oci.image.index.v1+json ]; then
    digest=$(jq -r '[.manifests[] | select(.platform.os != "unknown")][0].digest' <<<"$manifest")
    manifest=$(aws ecr batch-get-image --registry-id "$REGISTRY_ID" --repository-name "$1" \
      --image-ids imageDigest="$digest" --query 'images[0].imageManifest' --output text)
  fi
  config=$(jq -r .config.digest <<<"$manifest")
  url=$(aws ecr get-download-url-for-layer --registry-id "$REGISTRY_ID" --repository-name "$1" \
    --layer-digest "$config" --query downloadUrl --output text)
  curl -fsS "$url" | jq -r --arg l "$label" '.config.Labels[$l] // empty'
}

[[ $new =~ ^[0-9a-f]{40}$ || $new =~ ^c[0-9]+$ ]] || { fail release "\`$new\` is not a full commit SHA"; exit 1; }
echo "### Release check: \`$new\`" >>"$summary"

for repo in $REPOSITORIES; do
  if ! aws ecr describe-images --registry-id "$REGISTRY_ID" --repository-name "$repo" \
      --image-ids imageTag="dev-$new" >/dev/null 2>&1; then
    fail "$repo" "dev never ran this commit: no \`dev-$new\` image"
    continue
  fi
  [ "$new" = "$current" ] && continue
  new_list=$(migrations "$repo" "dev-$new")
  current_list=$(migrations "$repo" "sha-$current")
  if [ -z "$new_list" ] || [ -z "$current_list" ]; then
    fail "$repo" "an image records no migrations, so a rollback cannot be ruled out"
    continue
  fi
  missing=$(comm -13 <(sort <<<"$new_list") <(sort <<<"$current_list"))
  if [ -n "$missing" ]; then
    fail "$repo" "prod's database has migrations this release lacks: $(paste -sd, - <<<"$missing")"
  fi
done

[ "$failed" = 0 ] && echo "- **Passed:** dev ran both images, and no migration is lost." >>"$summary"
exit "$failed"
