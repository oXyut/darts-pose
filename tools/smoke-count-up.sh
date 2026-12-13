#!/usr/bin/env bash
# Synthetic data only. No app launches, media, peripherals or audio.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
compile() {
    local name="$1"
    shift
    local fixture="$out/$name.swift"
    for source in "$@"; do
        cat "$source" >> "$fixture"
        printf '\n' >> "$fixture"
    done
    sed -E 's/^@main[[:space:]]*//' "tests/$name.swift" >> "$fixture"
    if rg -q 'static func main\(\) throws' "tests/$name.swift"; then
        printf '\ntry %s.main()\n' "$name" >> "$fixture"
    else
        printf '\n%s.main()\n' "$name" >> "$fixture"
    fi
    local flags=()
    if [[ "$name" == EvidenceStorageSmoke ]]; then flags+=(-D POSE_COUNTUP_VERIFICATION); fi
    xcrun swift -swift-version 5 ${flags[@]+"${flags[@]}"} "$fixture"
    printf '%s passed\n' "$name"
}
compile CoachingEvidenceCoreSmoke MacLab/CoachingEvidence.swift
compile ThrowEventMatcherSmoke MacLab/ThrowEventMatcher.swift
compile BoardDistanceValidationSmoke MacLab/BoardMeasurement.swift MacLab/BoardDistanceValidation.swift
compile TwoViewPoseFeaturesSmoke PoseTrack/CaptureObservationTap.swift MacLab/TwoViewPoseFeatures.swift
compile CountUpCoreSmoke MacLab/CountUpCore.swift
compile CountUpIntegrationSmoke PoseTrack/CaptureObservationTap.swift PoseTrack/LivePoseStream.swift MacLab/LivePoseReleaseAdapter.swift MacLab/BoardMeasurement.swift \
    MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift MacLab/ThrowEventMatcher.swift \
    MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift MacLab/ObservationArchive.swift \
    MacLab/CountUpIntegration.swift MacLab/CountUpLiveSession.swift MacLab/CountUpHistory.swift
compile CountUpEvidenceSmoke PoseTrack/CaptureObservationTap.swift MacLab/BoardMeasurement.swift \
    MacLab/BoardDistanceValidation.swift MacLab/TwoViewPoseFeatures.swift MacLab/ThrowEventMatcher.swift \
    MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift MacLab/ObservationArchive.swift \
    MacLab/CountUpIntegration.swift MacLab/CountUpHistory.swift MacLab/CountUpEvidence.swift
compile EvidenceStorageSmoke PoseTrack/CaptureObservationTap.swift PoseTrack/LabPeer.swift
