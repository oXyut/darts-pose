#!/usr/bin/env bash
# Synthesized board pixels and timestamps only.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
fixture="$out/RunLiveBoardImpactAdapter.swift"
for source in PoseTrack/CaptureObservationTap.swift MacLab/BoardMeasurement.swift MacLab/LiveImpact.swift \
    MacLab/BoardDistanceValidation.swift MacLab/LiveBoardImpactAdapter.swift MacLab/ThrowEventMatcher.swift \
    MacLab/TwoViewPoseFeatures.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/ObservationArchive.swift MacLab/CountUpIntegration.swift MacLab/CountUpHistory.swift; do
    cat "$source" >> "$fixture"
    printf '\n' >> "$fixture"
done
printf '#sourceLocation(file: "tests/LiveBoardImpactAdapterSmoke.swift", line: 1)\n' >> "$fixture"
sed -E 's/^@main[[:space:]]*//' tests/LiveBoardImpactAdapterSmoke.swift >> "$fixture"
printf '\ntry LiveBoardImpactAdapterSmoke.main()\n' >> "$fixture"
xcrun swift -swift-version 5 "$fixture"
