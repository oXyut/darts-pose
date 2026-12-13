#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
{
  echo 'import Foundation'
  sed -n '/^struct Joint:/,/^struct Telemetry {/p' PoseTrack/Pipeline.swift | sed '$d'
  sed -n '/^enum CaptureLayout:/,/^struct AlignedPreview /p' PoseTrack/Pipeline.swift | sed '$d'
  echo 'enum TrackError: Error { case writer(String), noFrames, badCapture }'
} > "$tmp/Types.swift"
xcrun swiftc -swift-version 5 -suppress-warnings -parse-as-library "$tmp/Types.swift" PoseTrack/LabPeer.swift PoseTrack/CaptureObservationTap.swift PoseTrack/EvidenceMovieSink.swift PoseTrack/Take.swift MacLab/ThreeRun.swift tests/TakeTimingSmoke.swift -o "$tmp/smoke"
"$tmp/smoke"
python3 - <<'PY'
import runpy
module = runpy.run_path('tools/check-lab-sync.py')
align, interval = (module[name] for name in ('alignment', 'light_interval'))
mac = {'first_saved_frame_host_s':1001}
phone = {'capture_timing':{'first_saved_frame_host_s':1020}}
pre = {'phone_minus_mac_s':20,'mac_probe_midpoint_host_s':999,'best_rtt_s':0.005}
post = {'phone_minus_mac_s':20,'mac_probe_midpoint_host_s':1006}
assert align(mac,phone,pre)['phone_zero_on_mac_timeline_s'] == -1
assert align(mac,phone,pre,post)['clock_basis'] == 'interpolated_pre_and_post'
try: align(mac,phone,pre,pre)
except ValueError: pass
else: raise AssertionError('Accepted invalid probe order')
assert align(mac,phone,pre)['pre_best_rtt_s'] == 0.005
assert interval(8,8.033,9.010,9.043,-1)['residual_interval_s'] == [-0.023,0.043]
for edge in ((8,8,9,9.03),(float('nan'),8,9,9.03)):
    try: interval(*edge,-1)
    except ValueError: pass
    else: raise AssertionError('Accepted invalid light bracket')
print('Clock alignment, RTT, light-edge ranges and invalid input passed')
PY
