# Shared helpers for scripts/*.sh. Source it; don't run it.
# shellcheck shell=bash
#
# Every script reads the environment it deploys to from MFB_DEPLOY_CONFIG: a JSON
# document of names and IDs (nothing secret) that the infra repo produces from its
# Terraform outputs.
#   - In GitHub Actions it is the AWS_DEPLOY_CONFIG environment variable, which
#     infra's scripts/configure-github-deploy.sh sets on each application repo.
#   - On a laptop, infra's scripts/*.sh wrappers build it from `terraform output`
#     and call these scripts, so both paths run the same code.
#
# Shape:
#   {
#     "environment": "staging", "region": "us-east-2",
#     "cluster_name": "...", "private_subnet_ids": ["subnet-..."],
#     "services": { "<name>": { "service_name": "... or null",
#                               "task_definition_family": "...",
#                               "security_group_id": "sg-...",
#                               "log_group_name": "...",
#                               "ecr_repository_url": "..." } },
#     "static_sites": { "<name>": { "bucket_name": "...", "distribution_id": "...",
#                                   "domain_name": "..." } }
#   }

die() {
  echo "error: $*" >&2
  exit 1
}

require_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || die "$tool is not installed"
  done
}

# load_deploy_config: checks MFB_DEPLOY_CONFIG and sets the Region from it.
load_deploy_config() {
  [[ -n "${MFB_DEPLOY_CONFIG:-}" ]] ||
    die "MFB_DEPLOY_CONFIG is not set (in GitHub Actions: the AWS_DEPLOY_CONFIG environment variable; see the infra repo's README)"
  jq -e 'type == "object" and has("cluster_name")' <<<"$MFB_DEPLOY_CONFIG" >/dev/null 2>&1 ||
    die "MFB_DEPLOY_CONFIG is not the expected JSON"
  local region
  region="$(config -r '.region // empty')"
  if [[ -n "$region" ]]; then
    export AWS_REGION="$region" AWS_DEFAULT_REGION="$region"
  fi
}

# config <jq args...>: runs jq over the deploy config.
config() {
  jq "$@" <<<"$MFB_DEPLOY_CONFIG"
}

# run_task <cluster> <subnets,comma-separated> <task-family> <container-name> <security-group> <log-group> <container-overrides-json>
# Starts one Fargate task from the family's latest revision in the private subnets,
# follows its logs until it stops, and returns the container's exit code.
run_task() {
  local cluster="$1" subnets="$2" family="$3" container="$4" sg="$5" log_group="$6" container_overrides="$7"
  local overrides run_output task_arn status result exit_code tail_pid

  overrides="$(jq -n --arg name "$container" --argjson c "$container_overrides" \
    '{containerOverrides: [({name: $name} + $c)]}')"

  echo "Starting a $family task..."
  run_output="$(aws ecs run-task \
    --cluster "$cluster" \
    --task-definition "$family" \
    --launch-type FARGATE \
    --network-configuration "awsvpcConfiguration={subnets=[$subnets],securityGroups=[$sg],assignPublicIp=DISABLED}" \
    --overrides "$overrides" \
    --output json)"

  task_arn="$(jq -r '.tasks[0].taskArn // empty' <<<"$run_output")"
  if [[ -z "$task_arn" ]]; then
    echo "error: the task did not start:" >&2
    jq '.failures' <<<"$run_output" >&2
    return 1
  fi
  echo "Task: $task_arn"
  echo "Following logs from $log_group (the task takes 30-60s to start)..."
  echo

  aws logs tail "$log_group" --follow --since 1m &
  tail_pid=$!

  while true; do
    status="$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task_arn" \
      --query 'tasks[0].lastStatus' --output text)"
    [[ "$status" == "STOPPED" ]] && break
    sleep 15
  done

  sleep 10 # let the log tail print the last lines
  kill "$tail_pid" 2>/dev/null || true
  wait "$tail_pid" 2>/dev/null || true

  result="$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task_arn" \
    --query 'tasks[0].{exitCode: containers[0].exitCode, reason: stoppedReason, containerReason: containers[0].reason}' \
    --output json)"
  exit_code="$(jq -r '.exitCode // "unknown"' <<<"$result")"

  echo
  echo "Task stopped. Exit code: $exit_code"
  jq -r '"Stopped reason: \(.reason // "-")\nContainer reason: \(.containerReason // "-")"' <<<"$result"

  [[ "$exit_code" =~ ^[0-9]+$ ]] || return 1
  return "$exit_code"
}

# run_service_command <service> <command>
# Runs a command in a service's task definition (from the deploy config), like
# `heroku run`. The command is one string, which buildpack images run through a
# shell when the task's entrypoint is the buildpack launcher.
run_service_command() {
  local service="$1" command="$2" service_json
  service_json="$(config --arg s "$service" '.services[$s] // empty')"
  [[ -n "$service_json" ]] || die "no service named $service in the deploy config"

  echo "Running in $(config -r .environment)/$service: $command"
  run_task \
    "$(config -r .cluster_name)" \
    "$(config -r '.private_subnet_ids | join(",")')" \
    "$(jq -r .task_definition_family <<<"$service_json")" \
    "$service" \
    "$(jq -r .security_group_id <<<"$service_json")" \
    "$(jq -r .log_group_name <<<"$service_json")" \
    "$(jq -n --arg cmd "$command" '{command: [$cmd]}')"
}
