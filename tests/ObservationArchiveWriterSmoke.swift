import Foundation

@main enum WriterSmoke {
    static func expect(_ condition: Bool, _ label: String) throws {
        if !condition { throw NSError(domain: label, code: 1) }
    }

    final class Receipts: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(UUID, Bool)] = []
        let available = DispatchSemaphore(value: 0)

        func add(id: UUID, result: Result<Void, Error>) {
            let success: Bool
            switch result { case .success: success = true; case .failure: success = false }
            lock.lock()
            items.append((id, success))
            lock.unlock()
            available.signal()
        }

        func pop() -> (UUID, Bool) {
            lock.lock(); defer { lock.unlock() }
            return items.removeFirst()
        }

        func wait() throws -> (UUID, Bool) {
            try expect(available.wait(timeout: .now() + 40) == .success, "write timed out")
            return pop()
        }
    }

    static func makeStream(view: ObservationArchive.View) -> ObservationArchive.Stream {
        .init(id: UUID(), connectionEpoch: UUID(), view: view, width: 1920, height: 1080,
              orientation: "landscape", mirrored: false, cameraRevision: "synthetic-camera",
              calibrationRevision: "synthetic-calibration", estimatorRevision: "synthetic-estimator")
    }

    static func makeBatch(game: UUID, stream: ObservationArchive.Stream, start: Int, count: Int) -> ObservationArchive.Batch {
        let clock = ObservationArchive.Clock(id: UUID(), connectionEpoch: stream.connectionEpoch,
            sourceReferenceSeconds: 0, macReferenceSeconds: 1, macSecondsPerSourceSecond: 1,
            uncertaintySeconds: 0.004)
        let joints: [ObservationArchive.Joint] = (0..<33).map { .init(index: $0, x: 0.1234, y: 0.2345,
            z: -0.123, visibility: 0.95, presence: 0.97) }
        let frames: [ObservationArchive.Frame] = (start..<(start + count)).map { i in
            if i % 67 == 0 {
                return .init(sequence: Int64(i), captureSourceSeconds: nil, sourcePTS: nil,
                    sourceTimeScale: nil, clockID: nil, status: .notCaptured, joints: [])
            }
            return .init(sequence: Int64(i), captureSourceSeconds: Double(i) / 30, sourcePTS: Int64(i),
                sourceTimeScale: 30, clockID: clock.id, status: .observed, joints: joints)
        }
        return .init(schemaVersion: 1, gameID: game, id: UUID(), stream: stream, clocks: [clock],
                     frames: frames, candidates: [])
    }

    static func main() throws {
        let fm = FileManager.default
        let testRoot = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: testRoot) }
        let archive = ObservationArchive(root: testRoot.appendingPathComponent("serial"))
        let game = UUID()
        let front = makeStream(view: .front), side = makeStream(view: .side)
        let a = makeBatch(game: game, stream: front, start: 0, count: 120)
        let b = makeBatch(game: game, stream: side, start: 0, count: 120)
        let c = makeBatch(game: game, stream: front, start: 120, count: 120)

        let hold = DispatchSemaphore(value: 0)
        let writer = ObservationArchiveWriter(limits: .init(batchesInFlight: 2), persist: {
            if $0.id == a.id {
                try expect(hold.wait(timeout: .now() + 40) == .success, "gate expired")
            }
            try archive.save($0)
        })
        let receipts = Receipts()
        func submit(_ batch: ObservationArchive.Batch, to w: ObservationArchiveWriter) -> ObservationArchiveWriter.Admission {
            w.submit(batch, completion: { receipts.add(id: batch.id, result: $0) })
        }
        try expect(submit(a, to: writer) == .accepted, "first admitted")
        try expect(submit(b, to: writer) == .accepted, "second admitted")
        try expect(submit(c, to: writer) == .full, "writer did not return backpressure")
        try expect(submit(makeBatch(game: game, stream: front, start: 0, count: 121), to: writer) == .oversized,
                   "oversized admission")
        hold.signal()
        var observed = try receipts.wait()
        try expect(observed.0 == a.id && observed.1, "serial write order 1")
        observed = try receipts.wait()
        try expect(observed.0 == b.id && observed.1, "serial write order 2")
        try expect(submit(c, to: writer) == .accepted, "retry after backpressure")
        observed = try receipts.wait()
        try expect(observed.0 == c.id && observed.1, "serial write order 3")

        let blockedURL = testRoot.appendingPathComponent("blocked")
        try Data([1]).write(to: blockedURL)
        let blockedArchive = ObservationArchive(root: blockedURL)
        let badWriter = ObservationArchiveWriter(archive: blockedArchive)
        try expect(submit(a, to: badWriter) == .accepted, "failure admission")
        observed = try receipts.wait()
        try expect(observed.0 == a.id && !observed.1, "write fault reported as success")
        try expect(try Data(contentsOf: blockedURL) == Data([1]), "fault path overwritten")
        try fm.removeItem(at: blockedURL)
        let restartedWriter = ObservationArchiveWriter(archive: blockedArchive)
        try expect(submit(a, to: restartedWriter) == .accepted, "restart retry not admitted")
        observed = try receipts.wait()
        try expect(observed.0 == a.id && observed.1, "retry not persisted")
        try expect(try blockedArchive.batch(gameID: game, id: a.id) == a, "retry readback mismatch")

        // 24 throws × 8 synthetic seconds × 30 expected frames × 2 pose cameras.
        // The test does not simulate capture, transport, or live scheduling.
        let workloadRoot = testRoot.appendingPathComponent("workload")
        let workload = ObservationArchive(root: workloadRoot)
        let workloadWriter = ObservationArchiveWriter(archive: workload)
        var accepted = [UUID](), completed = 0, expectedBatchIDs = [UUID]()
        for i in stride(from: 0, to: 5760, by: 120) {
            for stream in [front, side] {
                let batch = makeBatch(game: game, stream: stream, start: i, count: 120)
                var admission = submit(batch, to: workloadWriter)
                while admission == .full {
                    let next = try receipts.wait()
                    try expect(next.1 && accepted[completed] == next.0, "backpressure reordered or lost batch")
                    completed += 1
                    admission = submit(batch, to: workloadWriter)
                }
                try expect(admission == .accepted, "unexpected admission")
                accepted.append(batch.id)
                expectedBatchIDs.append(batch.id)
            }
        }
        while completed < accepted.count {
            let next = try receipts.wait()
            try expect(next.1 && accepted[completed] == next.0, "workload reordered or lost batch")
            completed += 1
        }
        let afterRestart = ObservationArchive(root: workloadRoot)
        var frameCount = 0, missingCount = 0, sampleCount = 0
        for id in expectedBatchIDs {
            let batch = try afterRestart.batch(gameID: game, id: id)
            frameCount += batch.frames.count
            missingCount += batch.frames.filter { $0.status == .notCaptured }.count
            sampleCount += batch.frames.reduce(0) { $0 + $1.joints.count }
        }
        try expect(frameCount == 11_520 && missingCount == 172 && sampleCount == 374_484, "workload readback counts")
        print("PASS: saturation and explicit retry; oversized input; disk/path write failure and recovery; \(expectedBatchIDs.count) serial batches, \(frameCount) expected frames, \(missingCount) missing, \(sampleCount) joint values after reopen")
    }
}
