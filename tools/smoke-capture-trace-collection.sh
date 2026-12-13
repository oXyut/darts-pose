#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 -module-cache-path "$out/modules" \
  PoseTrack/CaptureObservationTap.swift MacLab/CaptureTraceArchive.swift MacLab/ObservationArchive.swift \
  MacLab/CaptureTraceInspection.swift MacLab/CaptureTraceCollectionGate.swift MacLab/CaptureTraceOwner.swift \
  tests/CaptureTraceCollectionSmoke.swift -o "$out/capture-trace-collection-smoke"
"$out/capture-trace-collection-smoke"
