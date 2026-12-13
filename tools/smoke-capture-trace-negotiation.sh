#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
xcrun swiftc -swift-version 5 -D POSE_TRACE_RECEIVER -suppress-warnings -parse-as-library \
  -module-cache-path "$out/modules" PoseTrack/LabPeer.swift PoseTrack/CaptureObservationTap.swift \
  MacLab/CaptureTraceArchive.swift MacLab/CaptureTraceCollectionGate.swift MacLab/CaptureTraceOwner.swift \
  MacLab/ThreeRun.swift MacLab/CaptureTraceAssembler.swift MacLab/CaptureTraceSessionPump.swift \
  tests/CaptureTraceNegotiationSmoke.swift -o "$out/smoke"
"$out/smoke"
