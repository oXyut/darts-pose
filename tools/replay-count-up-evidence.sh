#!/usr/bin/env bash
# Reads the explicitly selected local evidence directory. Does not launch a capture device.
set -euo pipefail
caller="$PWD"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
script="$out/Replay.swift"
for source in PoseTrack/CaptureObservationTap.swift PoseTrack/LivePoseStream.swift PoseTrack/SideReleaseDetector.swift PoseTrack/SideReleasePixels.swift MacLab/BoardMeasurement.swift MacLab/BoardDistanceValidation.swift \
    MacLab/TwoViewPoseFeatures.swift MacLab/ThrowEventMatcher.swift MacLab/CountUpCore.swift MacLab/CoachingEvidence.swift \
    MacLab/ObservationArchive.swift MacLab/CountUpHistory.swift MacLab/CountUpIntegration.swift MacLab/CountUpEvidence.swift MacLab/CountUpSideReplay.swift; do
    cat "$source" >> "$script"
    printf '\n' >> "$script"
done
cat >> "$script" <<'SWIFT'
func review(_ args: [String]) async throws {
    if args.count == 3, args[0] == "--side" {
        let archive = CountUpEvidence.Archive(folder: URL(fileURLWithPath: args[1]))
        let profile = try JSONDecoder().decode(CountUpSideReplay.Profile.self,
            from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        let result = try await CountUpSideReplay.run(archive: archive, profile: profile)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(result))
        FileHandle.standardOutput.write(Data([10]))
        return
    }
    guard args.count == 2 || args.count == 4 else {
        throw CountUpEvidence.Failure.invalidReference
    }
    let archive = CountUpEvidence.Archive(folder: URL(fileURLWithPath: args[0]))
    let decoder = JSONDecoder()
    let reference = try decoder.decode(CountUpEvidence.Reference.self,
        from: Data(contentsOf: URL(fileURLWithPath: args[1])))
    let revised: [CountUpCore.Event]?
    if args.count == 4 {
        revised = try decoder.decode([CountUpCore.Event].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
    } else { revised = nil }
    let result = try CountUpEvidence.replay(archive, reference: reference, revisedCandidates: revised,
                                            candidateRevision: args.count == 4 ? args[3] : nil)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    // The result is a comparison of candidate fields and the independent reference.
    FileHandle.standardOutput.write(try encoder.encode(result))
    FileHandle.standardOutput.write(Data([10]))
}
do { try await review(Array(CommandLine.arguments.dropFirst())) }
catch {
    FileHandle.standardError.write(Data("照合できませんでした。収録フォルダ・独立照合JSON・再処理版を確認してください。\n\(error)\n".utf8))
    exit(1)
}
SWIFT
cd "$caller"
xcrun swift -swift-version 5 "$script" "$@"
