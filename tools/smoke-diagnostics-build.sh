#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
for mode in regular diagnostics; do
    flags=(-swift-version 5)
    if [[ "$mode" == diagnostics ]]; then flags+=(-D POSE_DIAGNOSTICS_BUILD); fi
    xcrun swiftc "${flags[@]}" -suppress-warnings -parse-as-library \
      -module-cache-path "$out/modules" PoseTrack/LabPeer.swift PoseTrack/CaptureObservationTap.swift \
      MacLab/CaptureTraceArchive.swift MacLab/CaptureTraceOwner.swift MacLab/DartVisionReview.swift MacLab/BoardMeasurement.swift MacLab/LiveScore.swift MacLab/LiveImpact.swift MacLab/BoardVideo.swift \
      tests/DiagnosticsBuildSmoke.swift -o "$out/$mode"
    "$out/$mode"
done
xcrun swiftc -swift-version 5 -D POSE_DIAGNOSTICS_BUILD -D POSE_TRACE_RECEIVER \
  -suppress-warnings -parse-as-library -module-cache-path "$out/modules" \
  PoseTrack/LabPeer.swift PoseTrack/CaptureObservationTap.swift MacLab/CaptureTraceArchive.swift \
  MacLab/CaptureTraceCollectionGate.swift MacLab/CaptureTraceOwner.swift \
  MacLab/ThreeRun.swift MacLab/CaptureTraceAssembler.swift MacLab/CaptureTraceSessionPump.swift \
  tests/CaptureTraceNegotiationSmoke.swift -o "$out/negotiation"
"$out/negotiation"
python3 - <<'CHECK'
from pathlib import Path
import plistlib
for path in ['MacLab/DiagnosticsInfo.plist', 'PoseTrack/DiagnosticsInfo.plist']:
    p = plistlib.loads(Path(path).read_bytes())
    assert p['NSBonjourServices'] == ['_pose-diag-lab._tcp', '_pose-diag-lab._udp']
    assert p['CFBundleDisplayName'] == 'PoseTrack Diagnostics'
print('Diagnostics display names and Bonjour declarations passed')
CHECK
