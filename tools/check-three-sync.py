#!/usr/bin/env python3
"""Read a three-device folder and estimate each video zero on the Mac timeline."""
import argparse
import json
import math
import subprocess
import sys
import tempfile
from pathlib import Path


def seconds(data, key):
    value = data[key]
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError(f"invalid {key}")
    return value


def optional_seconds(data, key):
    return None if data.get(key) is None else seconds(data, key)


def align(mac_timing, clocks, mobile_runs):
    mac_zero = optional_seconds(mac_timing, "first_saved_frame_host_s")
    estimates = {}
    for device in ("iphone", "ipad"):
        mobile_zero = optional_seconds(mobile_runs.get(device, {}).get("capture_timing", {}), "first_saved_frame_host_s")
        if mac_zero is None or mobile_zero is None:
            estimates[device] = {"video_zero_on_mac_s": None, "best_rtt_s": None}
            continue
        offset = seconds(clocks[device], "remote_minus_mac_s")
        rtt = seconds(clocks[device], "best_rtt_s")
        if not 0 <= rtt < 0.25:
            raise ValueError(f"invalid {device} RTT")
        estimates[device] = {"video_zero_on_mac_s": round(mobile_zero - offset - mac_zero, 6),
                             "best_rtt_s": rtt}
    result = {"clock_basis": "pre_capture_probe", "measured_sync_error_s": None, "devices": estimates}
    if any(track["video_zero_on_mac_s"] is None for track in estimates.values()):
        result["alignment_status"] = "unknown"
    return result


def assess_timing(requested_start, mac_timing, clocks, mobile_runs, durations,
                  start_tolerance, duration_window, established_mappings=None):
    """Metadata only. Start offset and saved duration have independent results."""
    low, high = duration_window
    if not all(math.isfinite(v) for v in (requested_start, start_tolerance, low, high)) or not (start_tolerance >= 0 and 0 <= low <= high):
        raise ValueError("invalid acceptance window")
    result = {}
    for device in ("mac", "iphone", "ipad"):
        timing = mac_timing if device == "mac" else mobile_runs.get(device, {}).get("capture_timing", {})
        first = optional_seconds(timing, "first_saved_frame_host_s")
        offset = 0 if device == "mac" else optional_seconds(clocks.get(device, {}), "remote_minus_mac_s")
        estimate = None if first is None or offset is None else first - offset - requested_start
        mapping = (established_mappings or {}).get(device, {})
        known = device == "mac" or (mapping.get("established") is True and
                all(k in mapping for k in ("source_minus_common_s", "uncertainty_s")))
        uncertainty = 0
        if device != "mac" and known:
            offset, uncertainty = (seconds(mapping, k) for k in ("source_minus_common_s", "uncertainty_s"))
            if uncertainty < 0:
                raise ValueError("invalid clock bound")
        delta = None if first is None or not known else first - offset - requested_start
        duration = seconds(durations, device) if device in durations else None
        result[device] = {
            "estimated_start_delta_s": estimate,
            "start_delta_s": delta,
            "clock_mapping_established": known,
            "start_within_tolerance": None if delta is None else abs(delta) + uncertainty <= start_tolerance,
            "saved_duration_s": duration,
            "duration_within_window": None if duration is None else low <= duration <= high,
        }
    return result


def diagnostic_frame_and_presentation(bounds, durations):
    """Report capture-time evidence independently of MOV presentation duration."""
    result = {}
    for device, timing in bounds.items():
        diagnostic = timing.get("diagnostic_capture")
        if diagnostic is None:
            continue
        window = diagnostic["window"]
        start = seconds(window, "start_host_s")
        end = seconds(window, "end_host_s_exclusive")
        if end <= start:
            raise ValueError("invalid diagnostic capture window")
        first = optional_seconds(timing, "first_saved_frame_host_s")
        last = optional_seconds(timing, "last_saved_frame_host_s")
        duration = optional_seconds(durations, device)
        result[device] = {
            "capture_window_host_s": [start, end],
            "end_exclusive": True,
            "first_and_last_saved_frames_inside": None if first is None or last is None else start <= first <= last < end,
            "rejected_before_start": diagnostic["rejected_before_start"],
            "rejected_at_or_after_end": diagnostic["rejected_at_or_after_end"],
            "rejected_unmapped": diagnostic["rejected_unmapped"],
            "movie_session_end_native_s": optional_seconds(diagnostic, "movie_session_end_native_s"),
            "mov_presentation_duration_s": duration,
            "mov_presentation_exceeds_capture_window": None if duration is None else duration > end - start,
        }
    return result


def saved_frame_coverage(bounds, mappings, target):
    """Intervals come only from saved frame boundaries, never ACKs or media duration.

    An established mapping has an explicit source-minus-common offset and an
    uncertainty bound. Its provenance must be checked by the caller; RTT alone
    is not a proven uncertainty bound. Missing mappings/boundaries stay unknown.
    """
    start, end = target
    if not all(math.isfinite(v) for v in target) or not start < end:
        raise ValueError("invalid target window")
    tracks = {}
    for device in ("mac", "iphone", "ipad"):
        timing, mapping = bounds.get(device, {}), mappings.get(device, {})
        unknown = {"mapped_saved_interval_s": None, "guaranteed_saved_interval_s": None,
                   "covers_target": None}
        first = optional_seconds(timing, "first_saved_frame_host_s")
        last = optional_seconds(timing, "last_saved_frame_host_s")
        if first is None or last is None:
            tracks[device] = dict(unknown, reason="saved_boundary_unknown")
            continue
        if mapping.get("established") is not True or not all(k in mapping for k in ("source_minus_common_s", "uncertainty_s")):
            tracks[device] = dict(unknown, reason="clock_mapping_unknown")
            continue
        offset, uncertainty = (seconds(mapping, k) for k in ("source_minus_common_s", "uncertainty_s"))
        if uncertainty < 0 or last < first:
            raise ValueError("invalid clock bound or saved frame order")
        interval = [first - offset, last - offset]
        a, b = interval[0] + uncertainty, interval[1] - uncertainty
        guaranteed = [a, b] if a <= b else None
        tracks[device] = {"mapped_saved_interval_s": interval,
                          "guaranteed_saved_interval_s": guaranteed,
                          "covers_target": guaranteed is not None and guaranteed[0] <= start and guaranteed[1] >= end}
    known = all(t["mapped_saved_interval_s"] is not None for t in tracks.values())
    def intersection(key):
        if not known or any(t[key] is None for t in tracks.values()):
            return None
        a = max(t[key][0] for t in tracks.values())
        b = min(t[key][1] for t in tracks.values())
        return [a, b] if a <= b else None
    common, guaranteed = intersection("mapped_saved_interval_s"), intersection("guaranteed_saved_interval_s")
    return {"target_window_s": list(target), "tracks": tracks,
            "all_clock_mappings_and_boundaries_known": known,
            "common_interval_s": common,
            "common_span_s": None if not known else (0 if common is None else common[1] - common[0]),
            "guaranteed_common_interval_s": guaranteed,
            "conditional_on_supplied_clock_bounds": True,
            "target_satisfied": None if not known else all(t["covers_target"] for t in tracks.values())}


def self_test():
    mac = {"first_saved_frame_host_s": 10}
    clocks = {"iphone": {"remote_minus_mac_s": 100, "best_rtt_s": .01},
              "ipad": {"remote_minus_mac_s": -5, "best_rtt_s": .02}}
    runs = {"iphone": {"capture_timing": {"first_saved_frame_host_s": 109}},
            "ipad": {"capture_timing": {"first_saved_frame_host_s": 5.2}}}
    out = align(mac, clocks, runs)
    assert [value["video_zero_on_mac_s"] for value in out["devices"].values()] == [-1, .2]
    assert out["measured_sync_error_s"] is None
    known_start_maps = {d: {"established": True, "source_minus_common_s": o, "uncertainty_s": 0}
                        for d, o in (("iphone", 100), ("ipad", -5))}
    assessed = assess_timing(9, mac, clocks, runs, {"mac": 3, "iphone": 4, "ipad": 3.8}, .05, (3, 5), known_start_maps)
    unestablished = assess_timing(9, mac, clocks, runs, {"iphone": 4}, .05, (3, 5))
    assert unestablished["iphone"]["start_within_tolerance"] is None
    assert unestablished["iphone"]["duration_within_window"] is True
    assert assessed["mac"]["start_within_tolerance"] is False
    assert assessed["mac"]["duration_within_window"] is True
    assert assessed["iphone"]["start_within_tolerance"] is True
    assert assessed["ipad"]["start_within_tolerance"] is False
    evidence = {"window": {"start_host_s": 10, "end_host_s_exclusive": 14},
                "rejected_before_start": 1, "rejected_at_or_after_end": 3, "rejected_unmapped": 1}
    admitted = {"first_saved_frame_host_s": 10, "last_saved_frame_host_s": 13.99,
                "diagnostic_capture": evidence}
    diagnosis = diagnostic_frame_and_presentation({"mac": admitted, "iphone": runs["iphone"]["capture_timing"]},
                                                  {"mac": 6.98})
    assert diagnosis["mac"]["first_and_last_saved_frames_inside"] is True
    assert diagnosis["mac"]["mov_presentation_exceeds_capture_window"] is True
    assert diagnosis["mac"]["rejected_unmapped"] == 1 and "iphone" not in diagnosis
    assert diagnosis["mac"]["movie_session_end_native_s"] is None  # Older sidecar.
    bounded = {**admitted, "diagnostic_capture": {**evidence, "movie_session_end_native_s": 104}}
    diagnosis = diagnostic_frame_and_presentation({"mac": bounded}, {"mac": 4})
    assert diagnosis["mac"]["movie_session_end_native_s"] == 104
    assert diagnosis["mac"]["mov_presentation_exceeds_capture_window"] is False
    assert diagnostic_frame_and_presentation({"mac": {**admitted, "last_saved_frame_host_s": 14}}, {})[
        "mac"]["first_and_last_saved_frames_inside"] is False
    assert diagnostic_frame_and_presentation({"mac": {"diagnostic_capture": evidence}}, {})[
        "mac"]["first_and_last_saved_frames_inside"] is None
    # All files can be four seconds while the three saved-frame intervals overlap for only three.
    bounds = {"mac": {"first_saved_frame_host_s": 0, "last_saved_frame_host_s": 4},
              "iphone": {"first_saved_frame_host_s": 100, "last_saved_frame_host_s": 104},
              "ipad": {"first_saved_frame_host_s": -9, "last_saved_frame_host_s": -5}}
    maps = {d: {"established": True, "source_minus_common_s": o, "uncertainty_s": 0}
            for d, o in (("mac", 0), ("iphone", 100), ("ipad", -10))}
    coverage = saved_frame_coverage(bounds, maps, (0, 4))
    assert [t["mapped_saved_interval_s"] for t in coverage["tracks"].values()] == [[0, 4], [0, 4], [1, 5]]
    assert all(t["mapped_saved_interval_s"][1] - t["mapped_saved_interval_s"][0] == 4 for t in coverage["tracks"].values())
    assert coverage["common_interval_s"] == [1, 4] and coverage["common_span_s"] == 3
    assert coverage["target_satisfied"] is False
    unknown_maps = {k: v for k, v in maps.items() if k != "ipad"}
    assert saved_frame_coverage(bounds, unknown_maps, (0, 4))["target_satisfied"] is None
    assert saved_frame_coverage(bounds, unknown_maps, (0, 4))["common_span_s"] is None
    missing_last = {**bounds, "ipad": {"first_saved_frame_host_s": -9}}
    assert saved_frame_coverage(missing_last, maps, (0, 4))["target_satisfied"] is None
    wider_uncertainty = {k: {**v, "uncertainty_s": 1} for k, v in maps.items()}
    assert saved_frame_coverage(bounds, wider_uncertainty, (1, 4))["target_satisfied"] is False
    invalid_established = {k: {**v, "established": "false"} for k, v in maps.items()}
    assert saved_frame_coverage(bounds, invalid_established, (0, 4))["target_satisfied"] is None
    empty_guarantee = {k: {**v, "uncertainty_s": 3} for k, v in maps.items()}
    assert saved_frame_coverage(bounds, empty_guarantee, (0, 4))["guaranteed_common_interval_s"] is None
    print("Three-coverage: 4/4/4-second tracks, 3-second common span; missing mapping/boundary stays unknown; explicit clock bounds")
    runs["ipad"]["capture_timing"].clear()
    unknown = assess_timing(9, mac, clocks, runs, {}, .05, (3, 5))
    assert unknown["ipad"]["start_delta_s"] is None and unknown["ipad"]["duration_within_window"] is None
    assert align(mac, clocks, runs)["devices"]["ipad"]["video_zero_on_mac_s"] is None
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        fixtures = {
            "three-sync-request.json": {"schema_version": 2, "clocks": clocks, "mac_requested_start_host_s": 0},
            "mac-timing.json": bounds["mac"],
            "iphone-run.json": {"capture_timing": bounds["iphone"]},
            "maps.json": maps,
            "durations.json": {"mac": 4, "iphone": 4, "ipad": 4},
        }
        for name, content in fixtures.items():
            (folder / name).write_text(json.dumps(content))
        args = [sys.executable, __file__, tmp]
        plain = json.loads(subprocess.check_output(args))
        assert plain["alignment_status"] == "unknown"
        assert plain["devices"]["iphone"]["video_zero_on_mac_s"] == 0
        assert plain["devices"]["ipad"]["video_zero_on_mac_s"] is None
        detailed = json.loads(subprocess.check_output(args + [
            "--coverage-target", "0", "4", "--clock-mappings-json", str(folder / "maps.json"),
            "--durations-json", str(folder / "durations.json"), "--start-tolerance-s", ".05",
            "--duration-min-s", "3", "--duration-max-s", "5",
        ]))
        coverage = detailed["saved_frame_coverage"]
        assert coverage["tracks"]["ipad"]["reason"] == "saved_boundary_unknown"
        assert coverage["tracks"]["ipad"]["mapped_saved_interval_s"] is None
        assert coverage["common_interval_s"] is None and coverage["target_satisfied"] is None
        assert detailed["timing_assessment"]["ipad"]["start_within_tolerance"] is None
    print("Three-sync: missing device timing file produces partial JSON in both CLI modes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, nargs="?")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--durations-json", type=Path, help="Local metadata-only JSON: mac/iphone/ipad durations in seconds")
    parser.add_argument("--start-tolerance-s", type=float)
    parser.add_argument("--duration-min-s", type=float)
    parser.add_argument("--duration-max-s", type=float)
    parser.add_argument("--clock-mappings-json", type=Path, help="Established source-minus-common clock mappings and explicit uncertainty bounds")
    parser.add_argument("--coverage-target", type=float, nargs=2, metavar=("START", "END"))
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if args.folder is None:
        parser.error("pass a recording folder")
    def read(name):
        return json.loads((args.folder / name).read_text())
    def read_timing_file(name):
        try:
            return read(name)
        except FileNotFoundError:
            return {}

    try:
        request = read("three-sync-request.json")
        if request["schema_version"] not in (1, 2):
            raise ValueError("unsupported manifest version")
        mac_timing = read_timing_file("mac-timing.json")
        mobile_runs = {d: read_timing_file(f"{d}-run.json") for d in ("iphone", "ipad")}
        out = align(mac_timing, request["clocks"], mobile_runs)
        mappings = {} if args.clock_mappings_json is None else json.loads(args.clock_mappings_json.read_text())
        durations = {} if args.durations_json is None else json.loads(args.durations_json.read_text())
        if args.durations_json is not None:
            if None in (args.start_tolerance_s, args.duration_min_s, args.duration_max_s):
                parser.error("duration assessment requires explicit start tolerance and duration bounds")
            out["timing_assessment"] = assess_timing(seconds(request, "mac_requested_start_host_s"),
                mac_timing, request["clocks"], mobile_runs, durations, args.start_tolerance_s,
                (args.duration_min_s, args.duration_max_s), mappings)
        bounds = {"mac": mac_timing, **{d: run.get("capture_timing", {}) for d, run in mobile_runs.items()}}
        admission = diagnostic_frame_and_presentation(bounds, durations)
        if admission:
            out["diagnostic_frame_and_presentation"] = admission
        if args.coverage_target is not None:
            out["saved_frame_coverage"] = saved_frame_coverage(bounds, mappings, args.coverage_target)
        print(json.dumps(out, indent=2, allow_nan=False))
    except (OSError, KeyError, ValueError, TypeError) as exc:
        parser.exit(1, f"Cannot align captures: {exc}\n")


if __name__ == "__main__":
    main()
