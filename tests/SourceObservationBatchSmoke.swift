import Foundation

@main enum SourceObservationSmoke {
    static func expect(_ condition: Bool, _ name: String) throws {
        if !condition { throw NSError(domain: name, code: 1) }
    }

    final class Receipt: @unchecked Sendable {
        private let lock = NSLock()
        private var storedSuccess = false
        private let ready = DispatchSemaphore(value: 0)
        func receive(_ result: Result<Void, Error>) {
            lock.lock()
            if case .success = result { storedSuccess = true }
            lock.unlock()
            ready.signal()
        }
        func get() throws -> Bool {
            try expect(ready.wait(timeout: .now() + 20) == .success, "timed out")
            lock.lock(); defer { lock.unlock() }
            return storedSuccess
        }
    }

    static func main() throws {
        let game = UUID(), camera = UUID(), oldEpoch = UUID(), newEpoch = UUID()
        let oldClockID = UUID(), newClockID = UUID()
        func stream(_ epoch: UUID) -> ObservationArchive.Stream {
            .init(id: camera, connectionEpoch: epoch, view: .side, width: 1920, height: 1080,
                  orientation: "landscape", mirrored: false, cameraRevision: "synthetic",
                  calibrationRevision: nil, estimatorRevision: "synthetic-lite")
        }
        func clock(_ id: UUID, _ epoch: UUID) -> ObservationArchive.Clock {
            .init(id: id, connectionEpoch: epoch, sourceReferenceSeconds: 120, macReferenceSeconds: 130,
                  macSecondsPerSourceSecond: 1.000001, uncertaintySeconds: 0.003)
        }
        func timestamp(_ slot: Int64, clockID: UUID?) -> SourceObservationBatch.CaptureTime {
            .init(sourceHostSeconds: 120 + Double(slot) / 30, pts: 3_600 + slot,
                  timeScale: 30, clockID: clockID)
        }

        var b = try SourceObservationBatch(stream: stream(oldEpoch), gameID: game, batchID: UUID(),
            firstSequence: 40, clocks: [clock(oldClockID, oldEpoch)], maxFrames: 3)
        do {
            _ = try b.seal()
            throw NSError(domain: "sealed empty batch", code: 1)
        } catch SourceObservationBatch.Failure.empty {}
        do {
            try b.append(sequence: 41, epoch: oldEpoch, outcome: .notCaptured(nil))
            throw NSError(domain: "fabricated or skipped a frame", code: 1)
        } catch SourceObservationBatch.Failure.unexpectedSequence {}
        try b.append(sequence: 40, epoch: oldEpoch, outcome: .observed(timestamp(40, clockID: oldClockID), []))
        do {
            try b.append(sequence: 40, epoch: oldEpoch, outcome: .notCaptured(nil))
            throw NSError(domain: "duplicate slot accepted", code: 1)
        } catch SourceObservationBatch.Failure.unexpectedSequence {}
        try b.append(sequence: 41, epoch: oldEpoch, outcome: .notCaptured(nil))
        try b.append(sequence: 42, epoch: oldEpoch, outcome: .estimatorFailed(
            .init(sourceHostSeconds: nil, pts: 3_642, timeScale: 30, clockID: nil)))
        do {
            try b.append(sequence: 43, epoch: oldEpoch, outcome: .notCaptured(nil))
            throw NSError(domain: "producer limit ignored", code: 1)
        } catch SourceObservationBatch.Failure.limitReached {}
        let first = try b.seal()
        let retry = try b.seal()
        try expect(first == retry && first.id == retry.id, "retry changed a sealed batch")
        do {
            try b.append(sequence: 43, epoch: oldEpoch, outcome: .notCaptured(nil))
            throw NSError(domain: "modified sealed batch", code: 1)
        } catch SourceObservationBatch.Failure.sealed {}

        do {
            _ = try SourceObservationBatch(stream: stream(newEpoch), gameID: game, batchID: UUID(),
                firstSequence: 0, clocks: [clock(oldClockID, oldEpoch)])
            throw NSError(domain: "old-epoch clock reused", code: 1)
        } catch SourceObservationBatch.Failure.unexpectedEpoch {}
        var next = try SourceObservationBatch(stream: stream(newEpoch), gameID: game, batchID: UUID(),
            firstSequence: 0, clocks: [clock(newClockID, newEpoch)])
        do {
            try next.append(sequence: 0, epoch: oldEpoch, outcome: .observed(timestamp(0, clockID: oldClockID), []))
            throw NSError(domain: "late old-epoch event accepted", code: 1)
        } catch SourceObservationBatch.Failure.unexpectedEpoch {}
        do {
            try next.append(sequence: 0, epoch: newEpoch, outcome: .observed(timestamp(0, clockID: oldClockID), []))
            throw NSError(domain: "timestamp reused old offset", code: 1)
        } catch SourceObservationBatch.Failure.unknownClock {}
        let joint = ObservationArchive.Joint(index: 16, x: 0.6, y: 0.4, z: -0.2, visibility: 0.92, presence: 0.87)
        try next.append(sequence: 0, epoch: newEpoch, outcome: .observed(timestamp(0, clockID: newClockID), [joint]))
        try next.append(sequence: 1, epoch: newEpoch, outcome: .notCaptured(timestamp(1, clockID: newClockID)))
        let afterReconnect = try next.seal()

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // Force the first accepted write to fail before publication, then retry
        // the exact sealed payload and separately handle duplicate delivery.
        try Data([0]).write(to: root)
        let archive = ObservationArchive(root: root)
        let writer = ObservationArchiveWriter(archive: archive)
        func submit(_ batch: ObservationArchive.Batch, via w: ObservationArchiveWriter) throws -> Bool {
            let receipt = Receipt()
            try expect(w.submit(batch, completion: { receipt.receive($0) }) == .accepted, "write not admitted")
            return try receipt.get()
        }
        try expect(try !submit(first, via: writer), "disk fault not reported")
        try FileManager.default.removeItem(at: root)
        let restarted = ObservationArchiveWriter(archive: archive)
        try expect(try submit(retry, via: restarted), "retry failed")
        try expect(try submit(first, via: restarted), "duplicate retry was not idempotent")
        try expect(try submit(afterReconnect, via: restarted), "new epoch submission failed")

        let reopened = ObservationArchive(root: root)
        let old = try reopened.batch(gameID: game, id: first.id)
        let new = try reopened.batch(gameID: game, id: afterReconnect.id)
        try expect(old == first && new == afterReconnect, "capture records changed")
        try expect(old.frames.map(\.status) == [.observed, .notCaptured, .estimatorFailed] &&
            old.frames[0].joints.isEmpty && old.frames[0].sourcePTS == 3_640 &&
            old.frames[0].sourceTimeScale == 30 && old.frames[1].captureSourceSeconds == nil &&
            old.frames[2].sourcePTS == 3_642 && old.frames[2].captureSourceSeconds == nil && old.frames[2].clockID == nil, "source status or time collapsed")
        try expect(new.stream.id == old.stream.id && new.stream.connectionEpoch != old.stream.connectionEpoch &&
            new.frames[0].sequence == 0 && new.frames[0].clockID == newClockID &&
            new.frames[0].joints.first == joint && new.frames[1].status == .notCaptured &&
            new.frames[1].sourcePTS == 3_601, "reconnect lost epoch, sequence or timestamp")
        print("PASS: source IDs and exact PTS; observed-empty, capture dropout and estimator failure remain distinct; rejected missing/duplicate slots and stale epochs; same-ID retry and immutable readback")
    }
}
