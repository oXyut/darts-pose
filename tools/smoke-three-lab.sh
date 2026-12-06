#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library MacLab/ThreeRun.swift tests/ThreeRunSmoke.swift -o "$temp/three-smoke"
"$temp/three-smoke"
python3 tools/check-three-sync.py --self-test
