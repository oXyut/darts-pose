#!/usr/bin/env bash
# Synthetic BGRA inputs. No camera, saved footage, inference, app launch or signing.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
fixture="$out/SideRelease.swift"
for source in PoseTrack/CaptureObservationTap.swift PoseTrack/LivePoseStream.swift PoseTrack/SideReleaseDetector.swift PoseTrack/SideReleasePixels.swift \
    MacLab/BoardMeasurement.swift MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift \
    MacLab/ThrowEventMatcher.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/ObservationArchive.swift MacLab/CountUpIntegration.swift MacLab/CountUpHistory.swift \
    MacLab/LivePoseReleaseAdapter.swift MacLab/SideReleaseEvidenceBridge.swift; do
    cat "$source" >> "$fixture"
    printf '\n' >> "$fixture"
done
sed -E 's/^@main[[:space:]]*//' tests/SideReleaseDetectorSmoke.swift >> "$fixture"
printf '\ntry SideReleaseDetectorSmoke.main()\n' >> "$fixture"
xcrun swift -swift-version 5 "$fixture"
