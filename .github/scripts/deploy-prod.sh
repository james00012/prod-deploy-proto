#!/usr/bin/env bash
# Deploys the release file's commit to prod through release-deploy.
#   deployed      Prints the commit of release-deploy's last successful execution.
#   deploy <sha>  Waits for a deploy still running, then deploys <sha> and waits.
#                 Does nothing when prod already runs <sha>.
#   tag <sha>     Tags both images prod-<sha> and moves latest-prod to them.
# Reads RELEASE_DEPLOY_ARN, REPOSITORIES, GITHUB_STEP_SUMMARY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT.
set -eo pipefail
shopt -s inherit_errexit
summary() { printf '%s\n' "$@" | tee -a "$GITHUB_STEP_SUMMARY"; }

deployed() {
  local last
  last=$(aws stepfunctions list-executions --state-machine-arn "$RELEASE_DEPLOY_ARN" \
    --status-filter SUCCEEDED --max-results 1 --no-paginate \
    --query 'executions[0].executionArn' --output text)
  [[ -n "$last" && "$last" != None ]] || return 0
  aws stepfunctions describe-execution --execution-arn "$last" --query input --output text | jq -r .commit
}

deploy() {
  local commit=$1 running arn status name
  while :; do
    running=$(aws stepfunctions list-executions --state-machine-arn "$RELEASE_DEPLOY_ARN" \
      --status-filter RUNNING --query 'length(executions)' --output text)
    [[ "$running" == 0 ]] && break
    echo "A release deploy is still running; waiting."; sleep 15
  done
  if [[ "$(deployed)" == "$commit" ]]; then summary "Prod already runs $commit."; return 0; fi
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

add_tag() { # <repo> <from> <to>
  local manifest
  manifest=$(aws ecr batch-get-image --repository-name "$1" --image-ids imageTag="$2" \
    --query 'images[0].imageManifest' --output text)
  aws ecr put-image --repository-name "$1" --image-tag "$3" --image-manifest "$manifest" >/dev/null 2>&1 ||
    aws ecr describe-images --repository-name "$1" --image-ids imageTag="$3" >/dev/null
}

tag() {
  for repository in $REPOSITORIES; do
    add_tag "$repository" "sha-$1" "prod-$1"
    add_tag "$repository" "sha-$1" latest-prod
  done
  summary "Tagged both images prod-$1 and moved latest-prod to them."
}

case $1 in
  deployed) deployed ;;
  deploy) deploy "${2:?commit}" ;;
  tag) tag "${2:?commit}" ;;
  *) echo "usage: $0 deployed|deploy <sha>|tag <sha>" >&2; exit 2 ;;
esac
