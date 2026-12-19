#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

host="$(./scripts/swift.sh -print-target-info | jq -er '.paths.runtimeResourcePath')/host"
exec ./scripts/swift.sh -I "$host" -L "$host" scripts/check-boundaries.swift
