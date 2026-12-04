#!/usr/bin/env bash
set -euo pipefail

lock_file="${TMPDIR:-/private/tmp}/healthmule-xcode.lock"

exec /usr/bin/lockf -k -t 180 "${lock_file}" \
  /usr/bin/env HEALTHMULE_XCODE_LOCKED=1 "$@"
