#!/bin/bash
set -euo pipefail

bundle=net.posetrack.device.lab
if [[ $# != 2 || ( "$1" != "--observe" && "$1" != "--launch" ) || -z "$2" ]]; then
  echo "Usage: $0 --observe|--launch <paired iPhone name>" >&2
  exit 64
fi
mode=$1
device=$2
installed=$(xcrun devicectl --timeout 8 device info apps --device "$device" --filter "bundleIdentifier == '$bundle'")
if ! grep -Fq "$bundle" <<<"$installed"; then echo "POSETRACK_NOT_INSTALLED"; exit 2; fi
echo "POSETRACK_INSTALLED"
process_id() {
  local out
  out=$(xcrun devicectl --timeout 8 device info processes --device "$device") || return 3
  awk '/\/PoseTrack\.app\/PoseTrack([[:space:]]|$)/ {print $1}' <<<"$out"
}
pid=$(process_id)
if [[ "$mode" == "--observe" ]]; then
  if [[ -n "$pid" ]]; then echo "POSETRACK_PROCESS=$pid"; else echo "POSETRACK_NOT_RUNNING"; fi
  exit 0
fi
if [[ -n "$pid" ]]; then echo "ALREADY_RUNNING; no launch or termination performed"; exit 4; fi
xcrun devicectl --timeout 12 device process launch --device "$device" "$bundle"
sleep 2
pid=$(process_id)
if [[ ! "$pid" =~ ^[0-9]+$ ]]; then echo "LAUNCH_NOT_STABLE"; exit 5; fi
sleep 8
later=$(process_id)
if [[ "$later" != "$pid" ]]; then echo "PROCESS_EXITED_OR_CHANGED"; exit 6; fi
echo "SAME_PROCESS_AFTER_10S; UI and camera not verified"
