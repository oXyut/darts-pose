import Foundation

@main enum CaptureTracePumpSmoke {
    static func expect(_ result: Bool, _ label: String) throws {
        if !result { throw NSError(domain: label, code: 1) }
    }

    final class Updates: @unchecked Sendable {
        let begun = DispatchSemaphore(value: 0)
        let hold = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var collected: [CaptureTraceSessionPump.Update] = []
        var values: [CaptureTraceSessionPump.Update] {
            lock.lock(); defer { lock.unlock() }
            return collected
        }
        func add(_ update: CaptureTraceSessionPump.Update, gate: Bool) {
            lock.lock(); collected.append(update); lock.unlock()
            if update == .recording {
                begun.signal()
                if gate { _ = hold.wait(timeout: .now() + 15) }
            }
            if case .ended = update { ended.signal() }
            if update == .failed { ended.signal() }
        }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try CaptureTraceOwner(applicationSupport: root, optedIn: true, createIfMissing: false)
            throw NSError(domain: "viewing diagnostics made a new root", code: 1)
        } catch CaptureTraceOwner.Failure.missingSession {}
        try expect(!FileManager.default.fileExists(atPath: root.path), "default wrote locally")
        let owner = try CaptureTraceOwner(applicationSupport: root, optedIn: true)
        let received = Updates()
        let pump = CaptureTraceSessionPump(owner: owner, limit: 1) { received.add($0, gate: true) }
        let take = UUID()
        let stamp = CaptureObservationTap.Stamp(native: .init(value: 300, scale: 600, epoch: 0), sourceHostSeconds: nil)
        pump.submit(.began(take: take, session: nil, orientation: "landscape"))
        try expect(received.begun.wait(timeout: .now() + 15) == .success, "pump did not begin")
        pump.submit(.frame(take: take, sequence: 0, stamp: stamp, disposition: .noBody))
        pump.submit(.ended(take: take, reason: .interrupted, observationsIncomplete: true))
        pump.recordingFinished(success: true)
        received.hold.signal()
        try expect(received.ended.wait(timeout: .now() + 15) == .success, "terminal starved behind saturation")
        let first = try owner.retained()
        try expect(first.count == 1 && first[0].end == .cancelled && first[0].persistence == .unsealed &&
                   first[0].sealProblem == .queueSaturated && received.values.contains(.loss),
                   "local storage loss reported as retained complete")

        let next = UUID(), ok = Updates()
        let nextPump = CaptureTraceSessionPump(owner: owner) { ok.add($0, gate: false) }
        nextPump.submit(.began(take: next, session: nil, orientation: "landscape"))
        nextPump.submit(.frame(take: next, sequence: 0, stamp: stamp, disposition: .noBody))
        nextPump.submit(.ended(take: next, reason: .requested, observationsIncomplete: false))
        try expect(ok.ended.wait(timeout: .now() + .milliseconds(40)) == .timedOut,
                   "source end published a recording result before writer callback")
        nextPump.recordingFinished(success: false)
        try expect(ok.ended.wait(timeout: .now() + 15) == .success, "actual writer result omitted")
        let states = try owner.retained()
        guard let failedRecording = states.first(where: { $0.lease.takeID == next }) else {
            throw CaptureTraceOwner.Failure.missingSession
        }
        try expect(failedRecording.end == .failed && failedRecording.persistence == .sealed &&
                   failedRecording.observationsIncomplete == false,
                   "failed recording status incorrectly inherited observation completeness")
        print("PASS: catalog-only no write; bounded queue loss and reserved terminal; writer result separate from sealed observations")
    }
}
