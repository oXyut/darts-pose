import Foundation

/// A one-take, non-blocking bridge from the iOS capture queue to local disk.
/// Queue saturation invalidates sealing but never delays the recording.
final class CaptureTraceSessionPump: @unchecked Sendable {
    enum Update: Equatable {
        case recording, loss, ended(CaptureTraceOwner.State), failed
    }

    private let owner: CaptureTraceOwner
    private let notify: @Sendable (Update) -> Void
    private let queue = DispatchQueue(label: "PoseTrack.LocalCaptureTrace", qos: .utility)
    private let lock = NSLock()
    private let limit: Int
    private var outstanding = 0
    private var lost = false
    private var terminalAdmitted = false
    private var finalAdmitted = false
    // State below is accessed only on queue.
    private var lease: CaptureTraceOwner.Lease?
    private var assembler: CaptureTraceAssembler?
    private var written = 0
    private var endReason: CaptureObservationTap.EndReason?
    private var writeFailed = false

    init(owner: CaptureTraceOwner, limit: Int = 240, notify: @escaping @Sendable (Update) -> Void) {
        precondition((1...480).contains(limit))
        self.owner = owner
        self.limit = limit
        self.notify = notify
    }

    func submit(_ event: CaptureObservationTap.Event) {
        lock.lock()
        if terminalAdmitted || finalAdmitted { lock.unlock(); return }
        if case .ended(_, let reason, _) = event {
            terminalAdmitted = true
            // One reserved terminal slot; do not drop the reason when full.
            let didLose = lost
            queue.async {
                self.endReason = reason
                if !didLose { self.accept(event) }
                else { self.flushPartial() }
            }
            lock.unlock()
            return
        }
        if lost || outstanding >= limit {
            let first = !lost
            lost = true
            if first { queue.async { self.notify(.loss) } }
            lock.unlock()
            return
        }
        outstanding += 1
        queue.async {
            self.accept(event)
            self.lock.lock(); self.outstanding -= 1; self.lock.unlock()
        }
        lock.unlock()
    }

    /// Called with the existing recording writer's real result. Source end
    /// events alone do not prove that video or diagnostic data was saved.
    func recordingFinished(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !finalAdmitted else { return }
        finalAdmitted = true
        let saturated = lost
        queue.async {
            self.flushPartial()
            guard let lease = self.lease else { self.notify(.failed); return }
            let determination: CaptureTraceOwner.End
            if self.endReason == .suspended || self.endReason == .interrupted { determination = .cancelled }
            else { determination = success ? .finished : .failed }
            do {
                let loss: CaptureTraceOwner.SealProblem? =
                    self.writeFailed ? .chunkWriteFailed : saturated ? .queueSaturated :
                    self.endReason == nil ? .sourceEndMissing : nil
                let expected = loss == nil ? self.written : nil
                let state = try self.owner.end(determination, under: lease, expectedChunks: expected, knownLoss: loss)
                self.notify(.ended(state))
            } catch {
                self.notify(.failed)
            }
        }
    }

    private func accept(_ event: CaptureObservationTap.Event) {
        guard !writeFailed else { return }
        do {
            if case .began(let id, _, _) = event {
                guard lease == nil else { throw CaptureTraceArchive.Failure.invalidBoundary }
                lease = try owner.begin(takeID: id)
                assembler = try CaptureTraceAssembler(takeID: id)
                notify(.recording)
            }
            guard let lease, assembler != nil else { throw CaptureTraceArchive.Failure.invalidBoundary }
            if let chunk = try assembler?.receive(event) {
                try owner.append(chunk, under: lease)
                written += 1
            }
        } catch {
            markWriteFailure()
        }
    }

    private func flushPartial() {
        guard !writeFailed, let lease, let chunk = assembler?.flush() else { return }
        do {
            try owner.append(chunk, under: lease)
            written += 1
        } catch {
            markWriteFailure()
        }
    }

    private func markWriteFailure() {
        if !writeFailed { notify(.loss) }
        writeFailed = true
    }
}
