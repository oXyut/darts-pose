#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-$PWD/DerivedData/PoseMacLab.app}"
flags=(-swift-version 5 -D POSE_LIVE_ANALYSIS)
plist=MacLab/Info.plist
case "${2:-}" in
    "") ;;
    --unsigned) flags+=(-Xlinker -no_adhoc_codesign) ;;
    --unsigned-countup-verification)
        flags+=(-D POSE_COUNTUP_VERIFICATION -Xlinker -no_adhoc_codesign)
        plist=MacLab/CountUpVerificationInfo.plist
        ;;
    --unsigned-diagnostics)
        flags+=(-D POSE_DIAGNOSTICS_BUILD -Xlinker -no_adhoc_codesign)
        plist=MacLab/DiagnosticsInfo.plist
        ;;
    *) echo "Unknown build mode" >&2; exit 2 ;;
esac
mkdir -p "$app/Contents/MacOS"
cp "$plist" "$app/Contents/Info.plist"
xcrun swiftc "${flags[@]}" -O -D POSE_TRACE_RECEIVER -parse-as-library PoseTrack/LabPeer.swift PoseTrack/CaptureObservationTap.swift PoseTrack/EvidenceMovieSink.swift PoseTrack/LivePoseStream.swift PoseTrack/SideReleaseDetector.swift MacLab/CaptureTraceArchive.swift MacLab/CaptureTraceCollectionGate.swift MacLab/CaptureTraceOwner.swift MacLab/MacRecording.swift MacLab/MacLab.swift MacLab/ThreeRun.swift MacLab/ThreeLab.swift MacLab/BoardMeasurement.swift MacLab/BoardAutoCalibration.swift MacLab/BoardVideo.swift MacLab/LiveScore.swift MacLab/LiveImpact.swift MacLab/DartVisionReview.swift MacLab/BoardReview.swift MacLab/SyncReview.swift MacLab/SyncReviewSheet.swift \
    MacLab/ObservationArchive.swift MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift \
    MacLab/ThrowEventMatcher.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/CountUpIntegration.swift MacLab/CountUpLiveSession.swift MacLab/CountUpHistory.swift MacLab/CountUpHistoryView.swift MacLab/CountUpLiveView.swift MacLab/CountUpCaptureController.swift MacLab/CountUpLiveScoreAdapter.swift \
    MacLab/CountUpScoreOCR.swift MacLab/LiveBoardImpactAdapter.swift MacLab/LivePoseReleaseAdapter.swift MacLab/SideReleaseEvidenceBridge.swift MacLab/CountUpAcquisition.swift MacLab/CountUpEvidence.swift PoseTrack/SideReleasePixels.swift MacLab/CountUpSideReplay.swift -o "$app/Contents/MacOS/PoseMacLab"
if [[ -z "${2:-}" ]]; then
    codesign --force --sign - "$app"
    codesign --verify "$app"
fi
printf '%s\n' "$app"
