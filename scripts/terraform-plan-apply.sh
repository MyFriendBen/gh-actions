#!/usr/bin/env bash
#
# Plan a Terraform root module and, with --apply, apply exactly that plan.
#
# Usage:
#   scripts/terraform-plan-apply.sh <directory> [--apply]
#
# Example:
#   scripts/terraform-plan-apply.sh envs/staging           # plan only
#   scripts/terraform-plan-apply.sh envs/staging --apply   # plan, then apply it
#
# Order: init, validate, plan to a file, show the plan, then (with --apply, and only
# if the plan has changes) apply that file. The plan that is shown is the plan that is
# applied; nothing is re-planned in between.
#
# In GitHub Actions the plan also goes to the job summary, and `changes=true|false`
# and `applied=true|false` are written as step outputs. Terraform hides values marked
# sensitive, but a plan still shows names, ARNs and settings: use it in repos whose
# logs the right people can read.
#
# Requires: terraform, and AWS credentials for the module's state and resources.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  sed -n '5,10p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

APPLY=false
DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=true ;;
    -h | --help) usage ;;
    *)
      [[ -z "$DIR" ]] || usage
      DIR="$1"
      ;;
  esac
  shift
done
[[ -n "$DIR" ]] || usage
[[ -d "$DIR" ]] || die "$DIR is not a directory"

require_tools terraform

# How long to wait for another run's state lock before giving up.
LOCK_TIMEOUT="${TERRAFORM_LOCK_TIMEOUT:-10m}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PLAN="$WORK/tfplan"

tf() { terraform -chdir="$DIR" "$@"; }

# set_output <name> <value>: a step output in GitHub Actions; nothing elsewhere.
set_output() {
  [[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$1=$2" >>"$GITHUB_OUTPUT"
}

# summarize <heading> <file>: adds a collapsed block to the GitHub job summary.
# The summary has a size limit, so a very long plan is cut (the log has all of it).
summarize() {
  [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || return 0
  {
    echo "### $1"
    echo
    echo '<details><summary>Show</summary>'
    echo
    echo '```'
    head -c 900000 "$2"
    echo '```'
    echo
    echo '</details>'
    echo
  } >>"$GITHUB_STEP_SUMMARY"
}

echo "==> terraform init ($DIR)"
tf init -input=false

echo "==> terraform validate"
tf validate

echo "==> terraform plan"
set +e
tf plan -input=false -lock-timeout="$LOCK_TIMEOUT" -detailed-exitcode -out="$PLAN"
PLAN_EXIT=$?
set -e

# -detailed-exitcode: 0 = no changes, 1 = error, 2 = changes.
case "$PLAN_EXIT" in
  0)
    echo "No changes."
    set_output changes false
    set_output applied false
    [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || echo "### Terraform plan: $DIR — no changes" >>"$GITHUB_STEP_SUMMARY"
    exit 0
    ;;
  2) set_output changes true ;;
  *) die "terraform plan failed (exit $PLAN_EXIT)" ;;
esac

tf show -no-color "$PLAN" >"$WORK/plan.txt"
summarize "Terraform plan: $DIR — $(grep -E '^Plan:' "$WORK/plan.txt" | head -1 || echo 'changes')" "$WORK/plan.txt"

if [[ "$APPLY" != true ]]; then
  echo "Plan only: nothing was applied."
  set_output applied false
  exit 0
fi

echo "==> terraform apply"
tf apply -input=false -lock-timeout="$LOCK_TIMEOUT" "$PLAN"
set_output applied true
[[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || echo "Applied to \`$DIR\`." >>"$GITHUB_STEP_SUMMARY"
