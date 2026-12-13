#!/usr/bin/env bash
# Synthetic BGRA inputs. No camera, saved footage, model inference, or app launch.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library \
    PoseTrack/CaptureObservationTap.swift PoseTrack/LivePoseStream.swift PoseTrack/SideReleaseDetector.swift PoseTrack/SideReleasePixels.swift \
    MacLab/BoardMeasurement.swift MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift \
    MacLab/ThrowEventMatcher.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/ObservationArchive.swift MacLab/CountUpIntegration.swift MacLab/CountUpHistory.swift \
    MacLab/LivePoseReleaseAdapter.swift MacLab/SideReleaseEvidenceBridge.swift \
    tests/SideReleaseDetectorSmoke.swift -o "$out/side-release-smoke"
"$out/side-release-smoke"
