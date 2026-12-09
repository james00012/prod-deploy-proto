#!/usr/bin/env bash
# Deploys a fundamatic commit to prod through release-deploy.
#   wait          Waits until no release deploy is running.
#   reconcile     Makes prod-<commit> and latest-prod name the images
#                 of release-deploy's last successful execution.
#   deploy <sha>  Waits for a deploy still running, then deploys <sha> and waits.
#                 Skips when the newest execution succeeded for <sha>,
#                 or, with no execution yet, when latest-prod already names
#                 both images of <sha>.
#   tag <sha>     Tags both images prod-<sha> and moves latest-prod to them.
# Reads RELEASE_DEPLOY_ARN, REPOSITORIES, DEPLOY_PROFILE (Step Functions),
# ECR_PROFILE (the shared ECR), GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT,
# and GITHUB_STEP_SUMMARY and GITHUB_OUTPUT when set.
# deploy writes deployed=true or deployed=false to GITHUB_OUTPUT.
set -euo pipefail
shopt -s inherit_errexit
: "${REPOSITORIES:?}"

summary() { printf '%s\n' "$@" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
sfn() { aws --profile "$DEPLOY_PROFILE" stepfunctions "$@"; }
ecr() { aws --profile "$ECR_PROFILE" ecr "$@"; }
output() { echo "$1" >> "${GITHUB_OUTPUT:-/dev/null}"; }

# Prints "<status> <commit>" of the newest execution with that status,
# or of any status when given none, or nothing.
newest() { # [status]
  local filter=() arn
  [[ -n "${1:-}" ]] && filter=(--status-filter "$1")
  arn=$(sfn list-executions --state-machine-arn "$RELEASE_DEPLOY_ARN" "${filter[@]}" \
    --max-results 1 --no-paginate --query 'executions[0].executionArn' --output text)
  [[ -n "$arn" && "$arn" != None ]] || return 0
  sfn describe-execution --execution-arn "$arn" --query '[status,input]' --output json |
    jq -r '"\(.[0]) \(.[1] | fromjson | .commit)"'
}

digest() { # <repository> <tag>: prints the image digest, or nothing
  ecr describe-images --repository-name "$1" --image-ids imageTag="$2" \
    --query 'imageDetails[0].imageDigest' --output text 2> /dev/null || true
}

add_tag() { # <repository> <from tag> <to tag>
  local manifest
  manifest=$(ecr batch-get-image --repository-name "$1" --image-ids imageTag="$2" \
    --query 'images[0].imageManifest' --output text)
  # ECR refuses a put whose tag already names this manifest, which is fine.
  local want
  ecr put-image --repository-name "$1" --image-tag "$3" --image-manifest "$manifest" > /dev/null 2>&1 || {
    want=$(digest "$1" "$2")
    [[ -n "$want" && "$want" != None && "$(digest "$1" "$3")" == "$want" ]]
  }
}

wait_idle() {
  local running
  while :; do
    running=$(sfn list-executions --state-machine-arn "$RELEASE_DEPLOY_ARN" \
      --status-filter RUNNING --query 'length(executions)' --output text)
    [[ "$running" == 0 ]] && break
    echo "A release deploy is still running; waiting."
    sleep 30
  done
}

tag() { # <commit>
  local repository
  for repository in $REPOSITORIES; do
    add_tag "$repository" "sha-$1" "prod-$1"
    add_tag "$repository" "sha-$1" latest-prod
  done
  summary "Tagged both images prod-$1 and moved latest-prod to them."
}

reconcile() {
  local last
  last=$(newest SUCCEEDED)
  if [[ -z "$last" ]]; then
    echo "release-deploy has no successful execution yet, so latest-prod stays."
    return 0
  fi
  tag "${last#* }" > /dev/null
  echo "latest-prod names the images of ${last#* }, the last successful deploy."
}

deploy() { # <commit>
  local commit=$1 newest_run repository same=1 name arn status
  wait_idle
  newest_run=$(newest)
  if [[ "$newest_run" == "SUCCEEDED $commit" ]]; then
    summary "Prod already runs $commit."
    output deployed=false
    return 0
  fi
  if [[ -z "$newest_run" ]]; then
    for repository in $REPOSITORIES; do
      local want
      want=$(digest "$repository" "sha-$commit")
      [[ -n "$want" && "$want" == "$(digest "$repository" latest-prod)" ]] || same=0
    done
    if [[ "$same" == 1 ]]; then
      summary "Prod already runs $commit: latest-prod names both of its images."
      output deployed=false
      return 0
    fi
  fi
  name="${commit:0:12}-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  arn=$(sfn start-execution --state-machine-arn "$RELEASE_DEPLOY_ARN" --name "$name" \
    --input "$(jq -nc --arg c "$commit" '{commit: $c}')" --query executionArn --output text)
  echo "Started $arn"
  # A failed poll stops the job with AWS's error, not as a failed release.
  while :; do
    status=$(sfn describe-execution --execution-arn "$arn" --query status --output text)
    [[ "$status" == RUNNING ]] || break
    sleep 30
  done
  summary "Release deploy of $commit: $status (execution $name)."
  [[ "$status" == SUCCEEDED ]]
  output deployed=true
}

case ${1:-} in
  wait) wait_idle ;;
  reconcile) reconcile ;;
  deploy) deploy "${2:?commit}" ;;
  tag) tag "${2:?commit}" ;;
  *)
    echo "usage: $0 wait | reconcile | deploy <commit> | tag <commit>" >&2
    exit 2
    ;;
esac
