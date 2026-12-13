#!/usr/bin/env python3
"""Read build artifacts only; do not launch or sign them."""
from pathlib import Path
import hashlib
import plistlib
import subprocess

root = Path(__file__).resolve().parent.parent
out = root / "DerivedData/Diagnostics"
artifacts = [
    (out / "PoseTrackDiagnosticsMac.app", "net.posetrack.mac.diagnostics", True),
    (out / "iOS/Build/Products/Diagnostics-iphoneos/PoseTrackDiagnostics.app", "net.posetrack.device.diagnostics", False),
]
for app, identifier, mac in artifacts:
    content = app / "Contents" if mac else app
    info = plistlib.loads((content / "Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == identifier
    assert info["CFBundleDisplayName"] == "PoseTrack Diagnostics"
    assert info["NSBonjourServices"] == ["_pose-diag-lab._tcp", "_pose-diag-lab._udp"]
    assert not any("Photo" in key or "Microphone" in key for key in info)
    binary = content / "MacOS" / info["CFBundleExecutable"] if mac else content / info["CFBundleExecutable"]
    architecture = subprocess.check_output(["xcrun", "lipo", "-archs", str(binary)], text=True).strip()
    assert architecture == "arm64", architecture
    commands = subprocess.check_output(["xcrun", "otool", "-l", str(binary)], text=True)
    assert "LC_CODE_SIGNATURE" not in commands, "Main executable must remain unsigned"
    assert not (content / "_CodeSignature").exists()
    assert not (app / "embedded.mobileprovision").exists()
    # Swift can encode the 13-byte service name in immediate instructions.
    # The longer UI label confirms that the diagnostics conditional was compiled.
    assert b"PoseTrack Diagnostics" in binary.read_bytes(), "Missing compiled diagnostics label"
    if not mac:
        model = app / "pose_landmarker_lite.task"
        assert hashlib.sha256(model.read_bytes()).hexdigest() == "59929e1d1ee95287735ddd833b19cf4ac46d29bc7afddbbf6753c459690d574a"
    print(f"PASS: {identifier}: arm64, diagnostics identity/discovery, unsigned main executable" + (", pinned Lite model" if not mac else ""))
