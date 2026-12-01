#!/usr/bin/env python3
"""Estimate the two-file timeline mapping; it is not a measured sync error."""
import argparse
import json
import math
from pathlib import Path


def num(obj, key):
    v = obj[key]
    if not isinstance(v, (int, float)) or isinstance(v, bool) or not math.isfinite(v):
        raise ValueError(f"Invalid {key}")
    return float(v)


def alignment(mac, phone, pre, post=None):
    a = num(mac, "first_saved_frame_host_s")
    p = num(phone["capture_timing"], "first_saved_frame_host_s")
    offset = num(pre, "phone_minus_mac_s")
    basis = "pre_capture_probe"
    if post is not None:
        t0, t1 = (num(meta, "mac_probe_midpoint_host_s") for meta in (pre, post))
        after = num(post, "phone_minus_mac_s")
        if t1 <= t0:
            raise ValueError("Post-run clock probe precedes pre-run probe")
        frac = min(1, max(0, ((p-offset)-t0)/(t1-t0)))
        offset += frac * (after-offset)
        basis = "interpolated_pre_and_post"
    delta = p - offset - a
    return {"phone_zero_on_mac_timeline_s": round(delta, 6),
            "clock_basis": basis, "common_light_compared": False}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--light-mac", type=float)
    parser.add_argument("--light-phone", type=float)
    args = parser.parse_args()
    def read(name):
        return json.loads((args.folder/name).read_text())
    try:
        out = alignment(read("mac-timing.json"), read("iphone-run.json"), read("sync-request.json"),
                        read("post-sync.json") if (args.folder/"post-sync.json").is_file() else None)
        if args.light_mac is not None and args.light_phone is not None:
            if not all(math.isfinite(t) and t >= 0 for t in (args.light_mac,args.light_phone)):
                raise ValueError("Light indices must be finite and non-negative")
            out["common_light_residual_s"] = round(args.light_phone + out["phone_zero_on_mac_timeline_s"] - args.light_mac,6)
            out["common_light_compared"] = True
        elif args.light_mac is not None or args.light_phone is not None:
            raise ValueError("Pass both light indices")
        print(json.dumps(out,indent=2,allow_nan=False))
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.exit(1,f"Cannot align captures: {exc}\n")
