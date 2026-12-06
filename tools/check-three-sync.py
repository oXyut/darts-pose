#!/usr/bin/env python3
"""Read a three-device folder and estimate each video zero on the Mac timeline."""
import argparse
import json
import math
from pathlib import Path


def seconds(data, key):
    value = data[key]
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError(f"invalid {key}")
    return value


def align(mac_timing, clocks, mobile_runs):
    mac_zero = seconds(mac_timing, "first_saved_frame_host_s")
    estimates = {}
    for device in ("iphone", "ipad"):
        mobile_zero = seconds(mobile_runs[device]["capture_timing"], "first_saved_frame_host_s")
        offset = seconds(clocks[device], "remote_minus_mac_s")
        rtt = seconds(clocks[device], "best_rtt_s")
        if not 0 <= rtt < 0.25:
            raise ValueError(f"invalid {device} RTT")
        estimates[device] = {"video_zero_on_mac_s": round(mobile_zero - offset - mac_zero, 6),
                             "best_rtt_s": rtt}
    return {"clock_basis": "pre_capture_probe", "measured_sync_error_s": None, "devices": estimates}


def self_test():
    mac = {"first_saved_frame_host_s": 10}
    clocks = {"iphone": {"remote_minus_mac_s": 100, "best_rtt_s": .01},
              "ipad": {"remote_minus_mac_s": -5, "best_rtt_s": .02}}
    runs = {"iphone": {"capture_timing": {"first_saved_frame_host_s": 109}},
            "ipad": {"capture_timing": {"first_saved_frame_host_s": 5.2}}}
    out = align(mac, clocks, runs)
    assert [value["video_zero_on_mac_s"] for value in out["devices"].values()] == [-1, .2]
    assert out["measured_sync_error_s"] is None
    runs["ipad"]["capture_timing"].clear()
    try:
        align(mac, clocks, runs)
    except KeyError:
        print("Three-sync: independent offsets and missing first frame passed")
    else:
        raise AssertionError("missing timestamp was accepted")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, nargs="?")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if args.folder is None:
        parser.error("pass a recording folder")
    def read(name):
        return json.loads((args.folder / name).read_text())
    try:
        request = read("three-sync-request.json")
        if request["schema_version"] not in (1, 2):
            raise ValueError("unsupported manifest version")
        out = align(read("mac-timing.json"), request["clocks"],
                    {device: read(f"{device}-run.json") for device in ("iphone", "ipad")})
        print(json.dumps(out, indent=2, allow_nan=False))
    except (OSError, KeyError, ValueError, TypeError) as exc:
        parser.exit(1, f"Cannot align captures: {exc}\n")


if __name__ == "__main__":
    main()
