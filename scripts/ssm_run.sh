#!/usr/bin/env bash
# Usage: ssm_run.sh <instance-id> <command>
# Runs one shell command on the instance through SSM, prints its output and exits non-zero if it failed.
# The command must not contain double quotes or backslashes (it is embedded in JSON).
set -euo pipefail

instance=${1:?instance id}
command=${2:?command}

id=$(aws ssm send-command --instance-ids "$instance" --document-name AWS-RunShellScript \
  --parameters "{\"commands\":[\"$command\"]}" --query Command.CommandId --output text)

invocation() {
  aws ssm get-command-invocation --command-id "$id" --instance-id "$instance" --query "$1" --output text
}

status=Pending
for _ in $(seq 1 100); do
  sleep 3
  # The invocation can take a moment to appear after send-command.
  status=$(invocation Status 2>/dev/null) || continue
  case $status in
    Pending | InProgress | Delayed) ;;
    *) break ;;
  esac
done

invocation StandardOutputContent
invocation StandardErrorContent >&2
[[ $status == Success ]] || { echo "SSM command $status" >&2; exit 1; }
