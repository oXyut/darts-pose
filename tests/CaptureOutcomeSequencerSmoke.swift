import Foundation

@main enum CaptureOutcomeSmoke {
    static func expect(_ condition: Bool, _ name: String) throws {
        if !condition { throw NSError(domain: name, code: 1) }
    }

    static func main() throws {
        let epoch = UUID(), newEpoch = UUID(), game = UUID()
        func time(_ pts: Int64) -> SourceObservationBatch.CaptureTime {
            .init(sourceHostSeconds: nil, pts: pts, timeScale: 600, clockID: nil)
        }
        let joint = ObservationArchive.Joint(index: 13, x: 0.4, y: 0.6, z: nil, visibility: 0.8, presence: 0.91)
        var q = try CaptureOutcomeSequencer(epoch: epoch, firstSequence: 70, capacity: 7)

        // A first inference finishes after several later callbacks.
        let old = try q.captured(epoch: epoch, time: time(1200))
        let planned = try q.captured(epoch: epoch, time: time(1220))
        try q.resolve(planned, with: .deliberateSkip)
        try q.physicalDrop(epoch: epoch, time: nil)
        let busy = try q.captured(epoch: epoch, time: time(1260))
        try q.resolve(busy, with: .busySkip)
        let empty = try q.captured(epoch: epoch, time: time(1280))
        try q.resolve(empty, with: .noBody)
        let failed = try q.captured(epoch: epoch, time: time(1300))
        try q.resolve(failed, with: .estimatorError)
        let pose = try q.captured(epoch: epoch, time: time(1320))
        try q.resolve(pose, with: .pose([joint]))
        try expect(q.drain().isEmpty, "out-of-order inference crossed pending frame")
        do {
            _ = try q.captured(epoch: epoch, time: time(1340))
            throw NSError(domain: "bounds not enforced", code: 1)
        } catch CaptureOutcomeSequencer.Failure.capacity {}
        do {
            try q.resolve(planned, with: .busySkip)
            throw NSError(domain: "resolved twice", code: 1)
        } catch CaptureOutcomeSequencer.Failure.alreadyResolved {}

        do {
            try q.resolve(old, with: .pose([]))
            throw NSError(domain: "accepted empty pose as body", code: 1)
        } catch CaptureOutcomeSequencer.Failure.invalidInput {}
        try q.resolve(old, with: .pose([joint]))
        let events = q.drain()
        try expect(events.map(\.sequence) == Array(70...76), "source frame order")
        try expect(q.drain().isEmpty, "drained same events twice")
        let next = try q.captured(epoch: epoch, time: time(1340))
        try expect(next.sequence == 77, "capacity fault advanced sequence")
        try q.resolve(next, with: .noBody)
        try expect(q.drain().count == 1, "resumption after drain")
        do {
            try q.resolve(old, with: .pose([joint]))
            throw NSError(domain: "late completion rewrote drained frame", code: 1)
        } catch CaptureOutcomeSequencer.Failure.invalidTicket {}

        var restart = try CaptureOutcomeSequencer(epoch: newEpoch)
        let standalone = try restart.captured(epoch: newEpoch, time: time(20))
        do {
            try restart.resolve(next, with: .noBody)
            throw NSError(domain: "old epoch completed a new slot", code: 1)
        } catch CaptureOutcomeSequencer.Failure.wrongEpoch {}
        try restart.resolve(standalone, with: .noBody)
        try expect(restart.drain().first?.sequence == 0, "new epoch reused old sequence")

        let stream = ObservationArchive.Stream(id: UUID(), connectionEpoch: epoch, view: .front,
            width: 1920, height: 1080, orientation: "landscape", mirrored: false,
            cameraRevision: "synthetic", calibrationRevision: nil, estimatorRevision: "synthetic-lite")
        var producer = try SourceObservationBatch(stream: stream, gameID: game,
            batchID: UUID(), firstSequence: 70, clocks: [])
        for event in events {
            try producer.append(sequence: event.sequence, epoch: event.epoch, outcome: event.outcome)
        }
        let batch = try producer.seal()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = ObservationArchive(root: root)
        try archive.save(batch)
        let restored = try ObservationArchive(root: root).batch(gameID: game, id: batch.id)
        try expect(restored.frames.map(\.sourceDisposition) == [
            .pose, .deliberateSkip, .physicalDrop, .busySkip, .noBody, .estimatorError, .pose
        ], "distinct producer dispositions lost")
        try expect(restored.frames.map(\.sourcePTS) == [1200, 1220, nil, 1260, 1280, 1300, 1320] &&
            restored.frames[4].joints.isEmpty && restored.frames[0].joints.first == joint,
            "native PTS or original landmarks lost")
        let oldFrame = """
        {"sequence":99,"captureSourceSeconds":10.5,"sourcePTS":315,"sourceTimeScale":30,"status":"observed","joints":[]}
        """
        let legacy = try JSONDecoder().decode(ObservationArchive.Frame.self, from: Data(oldFrame.utf8))
        try expect(legacy.sourceDisposition == nil && legacy.status == .observed && legacy.sourcePTS == 315,
            "schema v1 read compatibility")
        let legacyAgain = try JSONEncoder().encode(legacy)
        try expect(String(decoding: legacyAgain, as: UTF8.self).contains("sourceDisposition") == false,
            "legacy frame gained a disposition on re-encoding")
        print("PASS: bounded read-ahead preserves callback sequence and exact PTS; six outcomes distinct; new epoch rejects stale completion; legacy v1 compatible")
    }
}
