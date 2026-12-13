#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 -module-cache-path "$out/modules" \
  PoseTrack/CaptureObservationTap.swift MacLab/CaptureTraceArchive.swift \
  MacLab/CaptureTraceAssembler.swift MacLab/CaptureTraceOwner.swift \
  MacLab/CaptureTraceSessionPump.swift tests/CaptureTraceSessionPumpSmoke.swift \
  -o "$out/capture-trace-pump-smoke"
"$out/capture-trace-pump-smoke"
