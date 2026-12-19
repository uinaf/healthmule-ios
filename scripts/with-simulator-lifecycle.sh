#!/usr/bin/env bash
set -euo pipefail

simulator_id="${1:-}"
if [[ -z "${simulator_id}" || "$#" -lt 2 ]]; then
  echo "usage: $0 <simulator-udid> <command> [args...]" >&2
  exit 64
fi
shift

is_booted() {
  ./scripts/xcrun.sh simctl list devices available --json |
    ./scripts/parse-booted-iphone-ids.sh |
    grep -Fx -- "${simulator_id}" >/dev/null
}

cleanup() {
  local status=$?
  trap - EXIT
  if ! is_booted; then
    echo "warning: Simulator ${simulator_id} shut down before the command finished." >&2
  elif ! ./scripts/xcrun.sh simctl shutdown "${simulator_id}"; then
    echo "warning: Failed to shut down owned Simulator ${simulator_id}." >&2
  fi
  exit "${status}"
}

if ! is_booted; then
  if ./scripts/xcrun.sh simctl boot "${simulator_id}"; then
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
  elif ! is_booted; then
    echo "error: Failed to boot Simulator ${simulator_id}." >&2
    exit 1
  fi
fi

./scripts/xcrun.sh simctl bootstatus "${simulator_id}"
"$@"
