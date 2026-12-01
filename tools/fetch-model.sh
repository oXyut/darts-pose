#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dst=PoseTrack/pose_landmarker_lite.task
tmp="$(mktemp "${dst}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
# Google AI Edge named revision, not the mutable "latest" URL.
curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120   'https://storage.googleapis.com/mediapipe-models/pose_landmarker/pose_landmarker_lite/float16/1/pose_landmarker_lite.task' -o "$tmp"
unzip -tq "$tmp"
mv "$tmp" "$dst"
shasum -a 256 "$dst"
