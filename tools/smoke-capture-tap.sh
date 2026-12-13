#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 -module-cache-path "$out/modules" \
  PoseTrack/CaptureObservationTap.swift tests/CaptureObservationTapSmoke.swift \
  -o "$out/capture-tap-smoke"
"$out/capture-tap-smoke"
