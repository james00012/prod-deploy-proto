#!/usr/bin/env bash
# Deploys the release file's commit to prod through release-deploy.
#   wait          Waits until no release deploy is running.
#   reconcile     Makes sure prod-<commit> and latest-prod name the images
#                 of release-deploy's last success.
#   deploy <sha>  Waits for a deploy still running, then deploys <sha> and waits.
#                 Skips only when the newest execution succeeded for <sha>,
#                 or, with no execution yet, when latest-prod already names
#                 both images of <sha>.
#   tag <sha>     Tags both images prod-<sha> and moves latest-prod to them.
# Reads RELEASE_DEPLOY_ARN, REPOSITORIES, GITHUB_STEP_SUMMARY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT.
set -eo pipefail
shopt -s inherit_errexit
summary() { printf '%s\n' "$@" | tee -a "$GITHUB_STEP_SUMMARY"; }

newest() { # <status filter or empty>: print "<status> <commit>" of the newest execution, or nothing
  local filter=() arn
  [[ -n "$1" ]] && filter=(--status-filter "$1")
  arn=$(aws stepfunctions list-executions --state-machine-arn "$RELEASE_DEPLOY_ARN" "${filter[@]}" \
    --max-results 1 --no-paginate --query 'executions[0].executionArn' --output text)
  [[ -n "$arn" && "$arn" != None ]] || return 0
  aws stepfunctions describe-execution --execution-arn "$arn" --query '[status,input]' --output json |
    jq -r '"\(.[0]) \(.[1] | fromjson | .commit)"'
}

digest() { # <repo> <tag>: print the image digest, or nothing
  aws ecr describe-images --repository-name "$1" --image-ids imageTag="$2" \
    --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || true
}

add_tag() { # <repo> <from> <to>
  local manifest
  manifest=$(aws ecr batch-get-image --repository-name "$1" --image-ids imageTag="$2" \
    --query 'images[0].imageManifest' --output text)
  # ECR refuses a put whose tag already names this manifest, which is fine.
  aws ecr put-image --repository-name "$1" --image-tag "$3" --image-manifest "$manifest" >/dev/null 2>&1 ||
    [[ "$(digest "$1" "$3")" == "$(digest "$1" "$2")" ]]
}

tag() {
  for repository in $REPOSITORIES; do
    add_tag "$repository" "sha-$1" "prod-$1"
    add_tag "$repository" "sha-$1" latest-prod
  done
  summary "Tagged both images prod-$1 and moved latest-prod to them."
}

reconcile() {
  local last
  last=$(newest SUCCEEDED)
  [[ -n "$last" ]] || return 0
  tag "${last#* }" >/dev/null
  echo "latest-prod names the images of ${last#* }, the last successful deploy."
}

wait_idle() {
  local running
  while :; do
    running=$(aws stepfunctions list-executions --state-machine-arn "$RELEASE_DEPLOY_ARN" \
      --status-filter RUNNING --query 'length(executions)' --output text)
    [[ "$running" == 0 ]] && break
    echo "A release deploy is still running; waiting."; sleep 15
  done
}

deploy() {
  local commit=$1 newest_run arn status name same=1
  wait_idle
  newest_run=$(newest "")
  if [[ "$newest_run" == "SUCCEEDED $commit" ]]; then
    summary "Prod already runs $commit."; return 0
  fi
  if [[ -z "$newest_run" ]]; then
    for repository in $REPOSITORIES; do
      [[ -n "$(digest "$repository" "sha-$commit")" && "$(digest "$repository" "sha-$commit")" == "$(digest "$repository" latest-prod)" ]] || same=0
    done
    if [[ "$same" == 1 ]]; then summary "Prod already runs $commit: latest-prod names both its images."; return 0; fi
  fi
  name="${commit:0:12}-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  arn=$(aws stepfunctions start-execution --state-machine-arn "$RELEASE_DEPLOY_ARN" --name "$name" \
    --input "$(jq -nc --arg c "$commit" '{commit: $c}')" --query executionArn --output text)
  echo "Started $arn"
  while :; do
    status=$(aws stepfunctions describe-execution --execution-arn "$arn" --query status --output text)
    [[ "$status" == RUNNING ]] || break; sleep 15
  done
  summary "Release deploy of $commit: $status (execution $name)."
  [[ "$status" == SUCCEEDED ]]
}

case $1 in
  wait) wait_idle ;;
  reconcile) reconcile ;;
  deploy) deploy "${2:?commit}" ;;
  tag) tag "${2:?commit}" ;;
  *) echo "usage: $0 wait|reconcile|deploy <sha>|tag <sha>" >&2; exit 2 ;;
esac
