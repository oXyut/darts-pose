#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
xcrun swiftc -swift-version 5 -suppress-warnings -parse-as-library   PoseTrack/LabPeer.swift MacLab/BoardMeasurement.swift MacLab/BoardVideo.swift MacLab/LiveImpact.swift   tests/BoardMeasurementSmoke.swift -o "$temp/test"
"$temp/test" "$@"
