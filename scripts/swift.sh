#!/usr/bin/env bash
set -euo pipefail

swift_tool="${HEALTHMULE_SWIFT_TOOL:-swift}"
if [[ "${swift_tool}" != "swift" && "${swift_tool}" != "swiftc" ]]; then
  echo "error: HEALTHMULE_SWIFT_TOOL must be swift or swiftc." >&2
  exit 1
fi

module_cache="${HEALTHMULE_MODULE_CACHE:-${TMPDIR:-/tmp}/healthmule-module-cache}"
mkdir -p "${module_cache}/clang" "${module_cache}/swiftpm"
export CLANG_MODULE_CACHE_PATH="${module_cache}/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="${module_cache}/swiftpm"
exec "$(dirname "$0")/xcrun.sh" "$swift_tool" "$@"
