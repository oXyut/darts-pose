#!/usr/bin/env bash
# Synthetic inputs only. No model evaluation or app launch.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library \
    PoseTrack/CaptureObservationTap.swift PoseTrack/LivePoseStream.swift \
    MacLab/BoardMeasurement.swift MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift \
    MacLab/ThrowEventMatcher.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/ObservationArchive.swift MacLab/CountUpIntegration.swift MacLab/CountUpHistory.swift \
    MacLab/LivePoseReleaseAdapter.swift tests/LivePoseReleaseAdapterSmoke.swift -o "$out/live-pose-smoke"
"$out/live-pose-smoke"
