import Foundation

@main enum Smoke {
    static func expect(_ condition: Bool, _ label: String) throws {
        if !condition { throw NSError(domain: label, code: 1) }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ObservationArchive(root: root)
        let game = UUID(), throwID = UUID(), id = UUID(), clockID = UUID(), epoch = UUID()
        let stream = ObservationArchive.Stream(id: UUID(), connectionEpoch: epoch, view: .front,
            width: 1920, height: 1080, orientation: "landscape", mirrored: false,
            cameraRevision: "synthetic", calibrationRevision: "calib-a", estimatorRevision: "estimator-a")
        let clock = ObservationArchive.Clock(id: clockID, connectionEpoch: epoch,
            sourceReferenceSeconds: 10, macReferenceSeconds: 20, macSecondsPerSourceSecond: 1,
            uncertaintySeconds: 0.004)
        let frames: [ObservationArchive.Frame] = [
            .init(sequence: 0, captureSourceSeconds: 10.5, sourcePTS: 315, sourceTimeScale: 30,
                  clockID: clockID, status: .observed, joints: [.init(index: 13, x: 0.2, y: 0.6, z: nil, visibility: 0.9, presence: nil)]),
            .init(sequence: 1, captureSourceSeconds: nil, sourcePTS: nil, sourceTimeScale: nil,
                  clockID: nil, status: .notCaptured, joints: []),
            .init(sequence: 2, captureSourceSeconds: 10.8, sourcePTS: 324, sourceTimeScale: 30,
                  clockID: clockID, status: .observed, joints: [.init(index: 13, x: 0.2, y: 0.4, z: nil, visibility: 0.8, presence: 0.99)])
        ]
        let candidate = ObservationArchive.Candidate(id: UUID(), kind: .release, frameSequence: 2,
            imageX: nil, imageY: nil, confidence: nil, label: nil,
            earliestSourceSeconds: 10.99, latestSourceSeconds: 11.01)
        func batch(version: Int = 1, frames input: [ObservationArchive.Frame]) -> ObservationArchive.Batch {
            .init(schemaVersion: version, gameID: game, id: id, stream: stream, clocks: [clock],
                  frames: input, candidates: [candidate])
        }
        let original = batch(frames: frames)
        try store.save(original)
        try store.save(original)
        do {
            try store.save(batch(frames: frames.filter { $0.sequence != 1 }))
            throw NSError(domain: "overwrote observations", code: 1)
        } catch ObservationArchive.Failure.conflict {}
        do {
            try store.save(batch(frames: frames + [frames[0]]))
            throw NSError(domain: "accepted duplicate frame", code: 1)
        } catch ObservationArchive.Failure.invalidInput {}
        do {
            try store.save(batch(version: 2, frames: frames))
            throw NSError(domain: "accepted unknown version", code: 1)
        } catch ObservationArchive.Failure.unsupportedVersion {}

        let file = root.appendingPathComponent(game.uuidString).appendingPathComponent("observations")
            .appendingPathComponent(id.uuidString + ".json")
        let before = try Data(contentsOf: file)
        let reopened = ObservationArchive(root: root)
        let saved = try reopened.batch(gameID: game, id: id)
        try expect(saved == original && saved.frames[1].status == .notCaptured && saved.clocks[0].uncertaintySeconds == 0.004,
                   "original observation or omission was lost")
        func replay(begin: Int, candidateID: UUID = candidate.id) -> ObservationArchive.FeatureRun {
            // This synthetic consumer checks replay; it is not the production statistic.
            let ys = saved.frames.compactMap { frame -> Double? in
                guard let capture = frame.captureSourceSeconds,
                      Int(((capture - 11) * 1000).rounded()) >= begin else { return nil }
                return frame.joints.first?.y
            }
            return .init(schemaVersion: 1, gameID: game, throwID: throwID, revisionID: UUID(),
                  algorithmRevision: "synthetic-mean", windowStartMs: begin, windowEndMs: -50,
                  batchIDs: [id], candidateIDs: [candidateID], values: ["y": ys.reduce(0, +) / Double(ys.count)])
        }
        let short = replay(begin: -300), long = replay(begin: -600)
        try reopened.save(short); try reopened.save(long); try reopened.save(long)
        do {
            try reopened.save(replay(begin: -600, candidateID: UUID()))
            throw NSError(domain: "accepted unlinked candidate", code: 1)
        } catch ObservationArchive.Failure.invalidInput {}
        let last = ObservationArchive(root: root)
        let old = try last.run(gameID: game, throwID: throwID, revisionID: short.revisionID)
        let new = try last.run(gameID: game, throwID: throwID, revisionID: long.revisionID)
        try expect(old == short && new == long, "revision read-back")
        try expect(old.values["y"] == 0.4 && new.values["y"] == 0.5, "replay window did not change result")
        let after = try Data(contentsOf: file)
        try expect(before == after, "replay mutated raw bytes")
        print("PASS: archive round trip; idempotence; rejected conflict, duplicate frames and unknown schema; candidate provenance; two immutable replay revisions")
    }
}
