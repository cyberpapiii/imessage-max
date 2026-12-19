#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../swift"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
npm install --prefix "$temp" --ignore-scripts --no-audit --no-fund --no-save @modelcontextprotocol/conformance@0.2.0
CI=true IMAX_CONFORMANCE="$temp/node_modules/.bin/conformance" swift test --disable-automatic-resolution --filter ConformanceTests
