#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library PoseTrack/LabPeer.swift tests/SourceReadinessSmoke.swift -o "$out/readiness"
"$out/readiness"
xcrun swiftc -swift-version 5 -parse-as-library PoseTrack/CaptureObservationTap.swift PoseTrack/EvidenceMovieSink.swift MacLab/MacRecording.swift tests/MacRecordingSmoke.swift -o "$out/recording"
"$out/recording"
xcrun swiftc -swift-version 5 -parse-as-library PoseTrack/CaptureObservationTap.swift MacLab/CaptureTraceArchive.swift MacLab/CaptureTraceOwner.swift PoseTrack/LocalRecordingStore.swift tests/ScopedRecordingDeletionSmoke.swift -o "$out/deletion"
"$out/deletion"
