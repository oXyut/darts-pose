#!/usr/bin/env python3
"""Check a PoseTrack folder; use ffprobe to include actual media timestamps."""
import argparse
import json
import math
from pathlib import Path
import shutil
import statistics
import subprocess
import sys

def require(ok, message):
    if not ok:
        raise ValueError(message)

def check(parent, no_media=False):
    meta = json.loads((parent / "run.json").read_text())
    require(meta["schema_version"] == 1, "Unsupported schema")
    with (parent / "landmarks.ndjson").open() as f:
        frames = [json.loads(line) for line in f]
    require(len(frames) == meta["pose_rows"], "JSONL count does not match run.json")
    require(sum(bool(f["joints"]) for f in frames) == meta["pose_detected"], "Wrong detection count")
    require(meta["camera_frames"] == meta["video_frames"] + meta["video_dropped"], "Wrong camera counts")
    require(meta["pose_attempts"] >= len(frames) + meta["pose_errors"], "Wrong pose counts")
    require(meta["video_frames"] > 0 and meta["height"] >= meta["width"] > 0, "Invalid portrait recording")
    prior = -1
    for f in frames:
        t, ms = f["t_ms"], f["inference_ms"]
        require(type(t) is int and prior < t <= meta["last_video_ms"], "Non-monotonic or out-of-range t_ms")
        require(math.isfinite(ms) and ms >= 0, "Invalid inference duration")
        prior = t
        require([j["i"] for j in f["joints"]] in ([], list(range(33))), "Missing/duplicate joint indices")
        for j in f["joints"]:
            for key in ("x", "y", "z"):
                require(math.isfinite(j[key]), "Non-finite coordinate")
            for key in ("visibility", "presence"):
                score = j.get(key)
                require(score is None or 0 <= score <= 1, "Invalid confidence")
    movie = parent / "video.mov"
    require(movie.stat().st_size > 0, "Empty video")
    if not no_media:
        require(shutil.which("ffprobe"), "ffprobe is required for video validation; or use --metadata-only")
        result = subprocess.run(
            ["ffprobe", "-v", "error", "-show_streams", "-show_frames",
             "-show_entries", "stream=codec_type,width,height:frame=best_effort_timestamp_time",
             "-of", "json", str(movie)], check=True, capture_output=True, text=True)
        probe = json.loads(result.stdout)
        require(len(probe["streams"]) == 1, "Expected one silent video stream")
        stream = probe["streams"][0]
        require(stream["codec_type"] == "video" and (stream["width"], stream["height"]) ==
                (meta["width"], meta["height"]), "Wrong stream type or dimensions")
        decoded = sorted(round(float(f["best_effort_timestamp_time"]) * 1000) for f in probe["frames"])
        require(len(decoded) == meta["video_frames"], "Decoded frame count mismatch")
        require(abs(decoded[-1] - meta["last_video_ms"]) <= 2, "Final timestamp mismatch")
        near = {t + shift for t in decoded for shift in range(-2, 3)}
        require(all(f["t_ms"] in near for f in frames), "Pose timestamp has no video frame within 2 ms")
    end = meta["last_video_ms"] / 1000
    times = sorted(f["inference_ms"] for f in frames)
    return {
        "video_check": "metadata_only" if no_media else "frames_and_pts",
        "duration_to_last_frame_s": end,
        "recorded_pose_fps": round((len(frames) - 1) * 1000 / (frames[-1]["t_ms"] - frames[0]["t_ms"]), 2) if len(frames) > 1 else None,
        "inference_ms_p50": round(statistics.median(times), 2) if times else None,
        "inference_ms_p95": round(times[math.ceil(len(times)*.95)-1], 2) if times else None,
        "pose_rows": len(frames),
        "pose_detected": meta["pose_detected"],
        "video_frames": meta["video_frames"],
        "camera_dropped": meta["camera_dropped"],
        "video_dropped": meta["video_dropped"],
    }

if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("folder", type=Path)
    p.add_argument("--metadata-only", action="store_true")
    a = p.parse_args()
    try:
        print(json.dumps(check(a.folder, a.metadata_only), indent=2))
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        print(f"FAILED: {exc}", file=sys.stderr)
        sys.exit(1)
