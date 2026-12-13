#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library MacLab/ThreeRun.swift \
  tests/DiagnosticsProbePolicySmoke.swift -o "$out/smoke"
"$out/smoke"
