#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-$PWD/DerivedData/PoseMacLab.app}"
flags=(-swift-version 5)
plist=MacLab/Info.plist
case "${2:-}" in
    "") ;;
    --unsigned) flags+=(-Xlinker -no_adhoc_codesign) ;;
    --unsigned-diagnostics)
        flags+=(-D POSE_DIAGNOSTICS_BUILD -Xlinker -no_adhoc_codesign)
        plist=MacLab/DiagnosticsInfo.plist
        ;;
    *) echo "Unknown build mode" >&2; exit 2 ;;
esac
mkdir -p "$app/Contents/MacOS"
cp "$plist" "$app/Contents/Info.plist"
xcrun swiftc "${flags[@]}" -O -D POSE_TRACE_RECEIVER -parse-as-library PoseTrack/LabPeer.swift PoseTrack/CaptureObservationTap.swift MacLab/CaptureTraceArchive.swift MacLab/CaptureTraceCollectionGate.swift MacLab/CaptureTraceOwner.swift MacLab/MacRecording.swift MacLab/MacLab.swift MacLab/ThreeRun.swift MacLab/ThreeLab.swift MacLab/BoardMeasurement.swift MacLab/BoardAutoCalibration.swift MacLab/BoardVideo.swift MacLab/LiveScore.swift MacLab/LiveImpact.swift MacLab/DartVisionReview.swift MacLab/BoardReview.swift MacLab/SyncReview.swift MacLab/SyncReviewSheet.swift \
    MacLab/ObservationArchive.swift MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift \
    MacLab/ThrowEventMatcher.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/CountUpIntegration.swift MacLab/CountUpHistory.swift MacLab/CountUpHistoryView.swift -o "$app/Contents/MacOS/PoseMacLab"
if [[ -z "${2:-}" ]]; then
    codesign --force --sign - "$app"
    codesign --verify "$app"
fi
printf '%s\n' "$app"
