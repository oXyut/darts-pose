#!/usr/bin/env bash
# Synthetic inputs only. No model evaluation, app launch or signing.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
fixture="$out/live-pose.swift"
for source in PoseTrack/CaptureObservationTap.swift PoseTrack/LivePoseStream.swift \
    MacLab/BoardMeasurement.swift MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift \
    MacLab/ThrowEventMatcher.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/ObservationArchive.swift MacLab/CountUpIntegration.swift MacLab/CountUpHistory.swift \
    MacLab/LivePoseReleaseAdapter.swift; do
    cat "$source" >> "$fixture"
    printf '\n' >> "$fixture"
done
sed -E 's/^@main[[:space:]]*//' tests/LivePoseReleaseAdapterSmoke.swift >> "$fixture"
printf '\ntry LivePoseReleaseAdapterSmoke.main()\n' >> "$fixture"
xcrun swift -swift-version 5 "$fixture"
