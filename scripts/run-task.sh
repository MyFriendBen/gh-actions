#!/usr/bin/env bash
#
# Run a one-off command in a service's task definition, like `heroku run`.
# Follows the logs until the command finishes and exits with its exit code.
#
# Usage:
#   MFB_DEPLOY_CONFIG='<json>' scripts/run-task.sh <service> "<command>"
#
# Example:
#   scripts/run-task.sh benefits-api-ops "python manage.py migrate"
#
# The command is passed as one string. For buildpack images this needs the service's
# entrypoint to be the buildpack launcher (benefits-api-ops is set up that way),
# which runs the string through a shell.
#
# Requires: aws (with credentials for the environment), jq.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

[[ $# -eq 2 ]] || { sed -n '6,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

require_tools aws jq
load_deploy_config
run_service_command "$1" "$2"
