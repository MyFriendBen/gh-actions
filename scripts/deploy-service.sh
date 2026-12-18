#!/usr/bin/env bash
#
# Build an application repo with Cloud Native Buildpacks, push the image to ECR, and
# deploy it to every task definition in the environment that uses that image
# (e.g. benefits-api and benefits-api-ops).
#
# Usage:
#   MFB_DEPLOY_CONFIG='<json>' scripts/deploy-service.sh <image-repository> <path-to-repo>
#       [--release-task <service> --release-command "<command>"] [--allow-dirty] [--rebuild]
#   scripts/deploy-service.sh --build-only <image-name> <path-to-repo>
#
# Example:
#   scripts/deploy-service.sh benefits-api ../benefits-api \
#       --release-task benefits-api-ops --release-command "bash bin/release.sh"
#
# Order:
#   1. Build and push the image, tagged with the repo's git commit (12 characters).
#      ECR tags are immutable, so a commit that is already pushed is not rebuilt.
#   2. Register a new revision of every task definition that uses the image.
#   3. With --release-task: run the release command on that task definition (the new
#      image) and stop if it fails. Like Heroku's release phase, this happens before
#      any service takes the new code, so migrations must work with the old code.
#   4. Update each service and wait for it to be stable on the new revision. A service
#      whose desired count is 0 is updated but not waited on.
#
# Build-time-only settings: if the repo has .github/aws-build.env (KEY=value lines), it
# is passed to the build. Use it for placeholders the build needs (e.g. settings
# `collectstatic` imports); nothing in it is kept in the image, and nothing secret
# belongs in it. BUILD_ENV_VARS (space-separated names) additionally passes those
# variables from this script's environment, for build-time values that are secret.
#
# --allow-dirty builds uncommitted changes, tagged <commit>-dirty-<timestamp>.
#
# --rebuild builds and deploys the commit even if its image is already in ECR, tagged
# <commit>-rebuild-<timestamp>. Use it to test a change to the build itself (these
# scripts, the builder, the runner) on a commit that is already deployed.
#
# --build-only builds the image into the local Docker daemon and stops: no push, no
# deploy, no AWS and no MFB_DEPLOY_CONFIG. It is what this repo's build check runs.
#
# Requires: pack (>= 0.35, for --platform), Docker running, git; and, unless
# --build-only, aws (with credentials for the environment) and jq.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

BUILDER="${BUILDER:-heroku/builder:24}"
PLATFORM="linux/amd64" # must match the task definitions' cpu_architecture (X86_64)

usage() {
  sed -n '7,14p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

ALLOW_DIRTY=false
REBUILD=false
BUILD_ONLY=false
RELEASE_TASK=""
RELEASE_COMMAND=""
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --allow-dirty) ALLOW_DIRTY=true ;;
    --rebuild) REBUILD=true ;;
    --build-only) BUILD_ONLY=true ;;
    --release-task)
      [[ $# -ge 2 ]] || usage
      RELEASE_TASK="$2"
      shift
      ;;
    --release-command)
      [[ $# -ge 2 ]] || usage
      RELEASE_COMMAND="$2"
      shift
      ;;
    -h | --help) usage ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
[[ ${#ARGS[@]} -eq 2 ]] || usage
if [[ -n "$RELEASE_TASK" && -z "$RELEASE_COMMAND" ]] || [[ -z "$RELEASE_TASK" && -n "$RELEASE_COMMAND" ]]; then
  die "--release-task and --release-command go together"
fi
if [[ "$BUILD_ONLY" == true && -n "$RELEASE_TASK" ]]; then
  die "--build-only does not deploy, so it cannot take --release-task"
fi
IMAGE_REPO_KEY="${ARGS[0]}"
SRC_DIR="$(cd "${ARGS[1]}" && pwd)"

if [[ "$BUILD_ONLY" == true ]]; then
  require_tools pack docker git
else
  require_tools pack docker aws jq git
  load_deploy_config
fi
docker info >/dev/null 2>&1 || die "Docker is not running"

# --- Which commit, and its tag ------------------------------------------------

COMMIT="$(git -C "$SRC_DIR" rev-parse --short=12 HEAD)"
if [[ -n "$(git -C "$SRC_DIR" status --porcelain)" ]]; then
  [[ "$ALLOW_DIRTY" == true ]] || die "$SRC_DIR has uncommitted changes (commit them, or pass --allow-dirty)"
  TAG="$COMMIT-dirty-$(date -u +%Y%m%d%H%M%S)"
elif [[ "$REBUILD" == true ]]; then
  TAG="$COMMIT-rebuild-$(date -u +%Y%m%d%H%M%S)"
else
  TAG="$COMMIT"
fi

# pack_build <image> [extra pack arguments...]: builds $SRC_DIR into <image>.
pack_build() {
  local image="$1"
  shift
  local build_env_args=() build_env_file="$SRC_DIR/.github/aws-build.env" name
  if [[ -f "$build_env_file" ]]; then
    echo "Using build-time settings from .github/aws-build.env"
    build_env_args+=(--env-file "$build_env_file")
  fi
  for name in ${BUILD_ENV_VARS:-}; do
    [[ -n "${!name:-}" ]] || die "BUILD_ENV_VARS names $name, which is not set"
    echo "Passing $name to the build"
    build_env_args+=(--env "$name") # name only: pack reads the value from the environment
  done

  pack build "$image" \
    --builder "$BUILDER" \
    --path "$SRC_DIR" \
    --platform "$PLATFORM" \
    "${build_env_args[@]+"${build_env_args[@]}"}" \
    "$@"
}

if [[ "$BUILD_ONLY" == true ]]; then
  IMAGE="$IMAGE_REPO_KEY:$TAG"
  echo "  Source:      $SRC_DIR ($TAG)"
  echo "  Image:       $IMAGE (local Docker only; not pushed, not deployed)"
  echo
  echo "Building with $BUILDER for $PLATFORM..."
  pack_build "$IMAGE"
  echo
  echo "Done: built $IMAGE."
  exit 0
fi

# --- What to deploy -----------------------------------------------------------

ENV_NAME="$(config -r .environment)"
CLUSTER="$(config -r .cluster_name)"

# Every service/task definition built from this image.
TARGETS="$(config -c --arg k "$IMAGE_REPO_KEY" \
  '[.services | to_entries[] | select(.value.ecr_repository_url | endswith("/" + $k))
    | {container: .key, family: .value.task_definition_family, service: .value.service_name,
       ecr_repository_url: .value.ecr_repository_url}]')"
[[ "$(jq length <<<"$TARGETS")" -gt 0 ]] || die "no services in $ENV_NAME use an image repository named $IMAGE_REPO_KEY"
ECR_URL="$(jq -r '.[0].ecr_repository_url' <<<"$TARGETS")"
REGISTRY="${ECR_URL%%/*}"
ECR_REPO_NAME="${ECR_URL#*/}"

if [[ -n "$RELEASE_TASK" ]]; then
  jq -e --arg t "$RELEASE_TASK" 'any(.[]; .container == $t)' <<<"$TARGETS" >/dev/null ||
    die "--release-task $RELEASE_TASK does not use the $IMAGE_REPO_KEY image"
fi

IMAGE="$ECR_URL:$TAG"

echo "  Environment: $ENV_NAME"
echo "  Source:      $SRC_DIR ($TAG)"
echo "  Image:       $IMAGE"
echo "  Deploys:     $(jq -r 'map(.container + (if .service then " (service)" else " (task definition)" end)) | join(", ")' <<<"$TARGETS")"
[[ -z "$RELEASE_TASK" ]] || echo "  Release:     $RELEASE_COMMAND (on $RELEASE_TASK)"
echo

# --- Build and push -----------------------------------------------------------

if aws ecr describe-images --repository-name "$ECR_REPO_NAME" --image-ids "imageTag=$TAG" >/dev/null 2>&1; then
  echo "Image $TAG is already in ECR; skipping the build."
else
  echo "Logging Docker in to $REGISTRY..."
  aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

  echo "Building with $BUILDER for $PLATFORM and pushing..."
  pack_build "$IMAGE" --publish
fi

# --- Register new task definition revisions -----------------------------------

# container name => new task definition ARN, as JSON
NEW_ARNS="{}"
for target in $(jq -c '.[]' <<<"$TARGETS"); do
  container="$(jq -r .container <<<"$target")"
  family="$(jq -r .family <<<"$target")"

  # Start from the latest revision (Terraform owns everything but the image).
  new_def="$(aws ecs describe-task-definition --task-definition "$family" --query taskDefinition --output json |
    jq --arg c "$container" --arg img "$IMAGE" '
      del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities,
          .registeredAt, .registeredBy, .deregisteredAt)
      | .containerDefinitions |= map(if .name == $c then .image = $img else . end)')"
  new_arn="$(aws ecs register-task-definition --cli-input-json "$new_def" \
    --query taskDefinition.taskDefinitionArn --output text)"
  echo "Registered $new_arn"
  NEW_ARNS="$(jq --arg c "$container" --arg a "$new_arn" '.[$c] = $a' <<<"$NEW_ARNS")"
done

# --- Release command ----------------------------------------------------------

if [[ -n "$RELEASE_TASK" ]]; then
  echo
  echo "Release phase: no service has the new code yet."
  run_service_command "$RELEASE_TASK" "$RELEASE_COMMAND" ||
    die "the release command failed; services were not updated and still run the previous version"
fi

# --- Roll out -----------------------------------------------------------------

for target in $(jq -c '.[] | select(.service)' <<<"$TARGETS"); do
  container="$(jq -r .container <<<"$target")"
  service="$(jq -r .service <<<"$target")"
  new_arn="$(jq -r --arg c "$container" '.[$c]' <<<"$NEW_ARNS")"

  echo
  aws ecs update-service --cluster "$CLUSTER" --service "$service" \
    --task-definition "$new_arn" --query 'service.serviceName' --output text >/dev/null
  desired="$(aws ecs describe-services --cluster "$CLUSTER" --services "$service" \
    --query 'services[0].desiredCount' --output text)"
  if [[ "$desired" == "0" ]]; then
    echo "Service $service updated (desired count is 0, so nothing starts; raise desired_count in Terraform)."
    continue
  fi

  echo "Waiting for $service to become stable..."
  aws ecs wait services-stable --cluster "$CLUSTER" --services "$service"
  # A failed deployment rolls back by itself and the service is "stable" again on the
  # old revision, so check which revision it settled on.
  running="$(aws ecs describe-services --cluster "$CLUSTER" --services "$service" \
    --query 'services[0].deployments[?status==`PRIMARY`] | [0].taskDefinition' --output text)"
  [[ "$running" == "$new_arn" ]] ||
    die "$service rolled back: it runs $running, not $new_arn. See the service's events and logs."
  echo "Service $service is running $TAG."
done

echo
echo "Done: $IMAGE_REPO_KEY $TAG is deployed to $ENV_NAME."
