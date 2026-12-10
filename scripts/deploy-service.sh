#!/usr/bin/env bash
#
# Build an application repo's image (with Cloud Native Buildpacks, or with a Dockerfile
# if --dockerfile is given), push it to ECR, and deploy it to every task definition in
# the environment that uses that image (e.g. benefits-api and benefits-api-ops).
#
# Usage:
#   MFB_DEPLOY_CONFIG='<json>' scripts/deploy-service.sh <image-repository> <path-to-repo>
#       [--release-task <service> --release-command "<command>"] [--allow-dirty]
#       [--dockerfile <path-in-repo>]
#
# Examples:
#   scripts/deploy-service.sh benefits-api ../benefits-api \
#       --release-task benefits-api-ops --release-command "bash bin/release.sh"
#   scripts/deploy-service.sh metabase ../data-queries --dockerfile dashboards/Dockerfile.web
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
# --dockerfile builds with `docker buildx build` instead of buildpacks, for a repo that
# ships its own Dockerfile. The path is relative to the repo, and the Dockerfile's
# directory is the build context. The build-time settings above do not apply to it.
#
# --allow-dirty builds uncommitted changes, tagged <commit>-dirty-<timestamp>.
#
# Requires: Docker running, aws (with credentials for the environment), jq, git, and
# pack (>= 0.35, for --platform) unless --dockerfile is used.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

BUILDER="${BUILDER:-heroku/builder:24}"
PLATFORM="linux/amd64" # must match the task definitions' cpu_architecture (X86_64)

usage() {
  sed -n '7,15p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

ALLOW_DIRTY=false
RELEASE_TASK=""
RELEASE_COMMAND=""
DOCKERFILE=""
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --allow-dirty) ALLOW_DIRTY=true ;;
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
    --dockerfile)
      [[ $# -ge 2 ]] || usage
      DOCKERFILE="$2"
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
IMAGE_REPO_KEY="${ARGS[0]}"
SRC_DIR="$(cd "${ARGS[1]}" && pwd)"

if [[ -n "$DOCKERFILE" ]]; then
  [[ -f "$SRC_DIR/$DOCKERFILE" ]] || die "$SRC_DIR/$DOCKERFILE not found"
  require_tools docker aws jq git
else
  require_tools pack docker aws jq git
fi
load_deploy_config
docker info >/dev/null 2>&1 || die "Docker is not running"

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

COMMIT="$(git -C "$SRC_DIR" rev-parse --short=12 HEAD)"
if [[ -n "$(git -C "$SRC_DIR" status --porcelain)" ]]; then
  [[ "$ALLOW_DIRTY" == true ]] || die "$SRC_DIR has uncommitted changes (commit them, or pass --allow-dirty)"
  TAG="$COMMIT-dirty-$(date -u +%Y%m%d%H%M%S)"
else
  TAG="$COMMIT"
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

  if [[ -n "$DOCKERFILE" ]]; then
    echo "Building $DOCKERFILE for $PLATFORM and pushing..."
    docker buildx build \
      --platform "$PLATFORM" \
      --file "$SRC_DIR/$DOCKERFILE" \
      --tag "$IMAGE" \
      --provenance=false \
      --push \
      "$(dirname "$SRC_DIR/$DOCKERFILE")"
  else
    BUILD_ENV_ARGS=()
    BUILD_ENV_FILE="$SRC_DIR/.github/aws-build.env"
    if [[ -f "$BUILD_ENV_FILE" ]]; then
      echo "Using build-time settings from .github/aws-build.env"
      BUILD_ENV_ARGS+=(--env-file "$BUILD_ENV_FILE")
    fi
    for name in ${BUILD_ENV_VARS:-}; do
      [[ -n "${!name:-}" ]] || die "BUILD_ENV_VARS names $name, which is not set"
      echo "Passing $name to the build"
      BUILD_ENV_ARGS+=(--env "$name") # name only: pack reads the value from the environment
    done

    echo "Building with $BUILDER for $PLATFORM and pushing..."
    pack build "$IMAGE" \
      --builder "$BUILDER" \
      --path "$SRC_DIR" \
      --platform "$PLATFORM" \
      "${BUILD_ENV_ARGS[@]+"${BUILD_ENV_ARGS[@]}"}" \
      --publish
  fi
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
