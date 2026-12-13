#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-$PWD/DerivedData/PoseMacLab.app}"
mkdir -p "$app/Contents/MacOS"
cp MacLab/Info.plist "$app/Contents/Info.plist"
xcrun swiftc -swift-version 5 -O -D POSE_TRACE_RECEIVER -parse-as-library PoseTrack/LabPeer.swift PoseTrack/CaptureObservationTap.swift MacLab/CaptureTraceArchive.swift MacLab/CaptureTraceCollectionGate.swift MacLab/CaptureTraceOwner.swift MacLab/MacLab.swift MacLab/ThreeRun.swift MacLab/ThreeLab.swift MacLab/BoardMeasurement.swift MacLab/BoardAutoCalibration.swift MacLab/BoardVideo.swift MacLab/LiveScore.swift MacLab/LiveImpact.swift MacLab/DartVisionReview.swift MacLab/BoardReview.swift MacLab/SyncReview.swift MacLab/SyncReviewSheet.swift -o "$app/Contents/MacOS/PoseMacLab"
codesign --force --sign - "$app"
codesign --verify "$app"
printf '%s\n' "$app"
