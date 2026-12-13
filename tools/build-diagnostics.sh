#!/usr/bin/env bash
# Only compiles and links. Does not sign, launch, install or enumerate devices.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
mode="${1:-all}"
case "$mode" in all|mac|ios) ;; *) echo 'Usage: bash tools/build-diagnostics.sh [all|mac|ios]' >&2; exit 2 ;; esac
out="$PWD/DerivedData/Diagnostics"
mkdir -p "$out"
if [[ "$mode" != ios ]]; then
    bash tools/build-mac-lab.sh "$out/PoseTrackDiagnosticsMac.app" --unsigned-diagnostics
fi
if [[ "$mode" != mac ]]; then
    model=PoseTrack/pose_landmarker_lite.task
    if [[ ! -f "$model" ]]; then bash tools/fetch-model.sh; fi
    printf '%s  %s\n' '59929e1d1ee95287735ddd833b19cf4ac46d29bc7afddbbf6753c459690d574a' "$model" | shasum -a 256 -c -
    xcodebuild -project PoseTrack.xcodeproj -scheme PoseTrackDiagnostics -configuration Diagnostics \
      -destination 'generic/platform=iOS' -derivedDataPath "$out/iOS" \
      -clonedSourcePackagesDirPath "$out/SourcePackages" \
      CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= build
fi
