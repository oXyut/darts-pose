#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
ffmpeg -hide_banner -loglevel error -f lavfi -i color=c=black:s=72x128:r=10:d=1 -an -c:v libx264 "$tmp/video.mov"
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
import re
import xml.etree.ElementTree as ET
root = Path(sys.argv[1])
root.joinpath("run.json").write_text(json.dumps(dict(schema_version=1, width=72, height=128, camera_frames=10,
    camera_dropped=0, video_frames=10, video_dropped=0, last_video_ms=900, pose_attempts=3, pose_errors=0,
    pose_rows=3, pose_detected=2)))
joints = [dict(i=i, x=.5, y=.5, z=0, visibility=.9) for i in range(33)]
root.joinpath("landmarks.ndjson").write_text("".join(json.dumps(dict(t_ms=t, inference_ms=8,
    joints=joints if t != 400 else []))+"\n" for t in (0,400,800)))
project = Path("PoseTrack.xcodeproj/project.pbxproj").read_text()
defined = set(re.findall(r"^ ([A-F0-9]{24}) =", project, flags=re.M))
assert len(defined) == 26 and set(re.findall(r"\b[A-F0-9]{24}\b", project)) == defined
for f in Path("PoseTrack").glob("*.swift"):
    assert f.name in project
scheme = ET.parse("PoseTrack.xcodeproj/xcshareddata/xcschemes/PoseTrack.xcscheme")
assert all(x.attrib["BlueprintIdentifier"] in defined for x in scheme.iter("BuildableReference"))
print("Project references, source inclusions and scheme XML passed")
PY
bash -n tools/fetch-model.sh
python3 tools/check-recording.py "$tmp"
python3 -c 'from pathlib import Path; import sys; p = Path(sys.argv[1]); p.write_text(p.read_text().replace(chr(34)+"t_ms"+chr(34)+": 800", chr(34)+"t_ms"+chr(34)+": 850"))' "$tmp/landmarks.ndjson"
if python3 tools/check-recording.py "$tmp"; then
  echo 'Bad alignment fixture unexpectedly passed'; exit 1
fi
python3 -c 'from pathlib import Path; import sys; p = Path(sys.argv[1]); p.write_text(p.read_text().replace(chr(34)+"t_ms"+chr(34)+": 850", chr(34)+"t_ms"+chr(34)+": 400"))' "$tmp/landmarks.ndjson"
if python3 tools/check-recording.py "$tmp"; then
  echo 'Non-monotonic fixture unexpectedly passed'; exit 1
fi
echo "Positive and negative fixture checks passed; no iOS code was executed."
