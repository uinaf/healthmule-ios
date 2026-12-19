#!/usr/bin/env bash
set -euo pipefail

jq -r '.devices[][] | select(.state == "Booted" and
  (.deviceTypeIdentifier | startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-"))) | .udid'
