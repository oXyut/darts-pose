import Foundation

/// The caller owns unsubmitted and failed batches. No backpressure outcome is
/// treated as an observation gap or successful persistence by this writer.
final class ObservationArchiveWriter: @unchecked Sendable {
    enum Admission: Equatable { case accepted, full, oversized }

    struct Limits {
        var batchesInFlight = 4
        var framesPerBatch = 120
        var jointsPerFrame = 64
        var clocksPerBatch = 32
        var candidatesPerBatch = 256
        var textBytes = 256
    }

    private let queue = DispatchQueue(label: "PoseTrack.ObservationArchiveWriter", qos: .utility)
    private let lock = NSLock()
    private let limits: Limits
    private let persist: @Sendable (ObservationArchive.Batch) throws -> Void
    private var outstanding = 0

    convenience init(archive: ObservationArchive, limits: Limits = .init()) {
        self.init(limits: limits, persist: { try archive.save($0) })
    }

    // A synchronous persistence adapter permits deterministic tests without camera input.
    init(limits: Limits, persist: @escaping @Sendable (ObservationArchive.Batch) throws -> Void) {
        precondition(limits.batchesInFlight > 0 && limits.framesPerBatch > 0 &&
                     limits.jointsPerFrame > 0 && limits.clocksPerBatch > 0 &&
                     limits.candidatesPerBatch > 0 && limits.textBytes > 0 && limits.textBytes < Int.max)
        self.limits = limits
        self.persist = persist
    }

    /// An accepted submission gets exactly one callback after the file write attempt.
    /// Full/oversized submissions get no callback and remain in the caller's custody.
    func submit(_ batch: ObservationArchive.Batch,
                completion: @escaping @Sendable (Result<Void, Error>) -> Void) -> Admission {
        guard fits(batch) else { return .oversized }

        lock.lock()
        defer { lock.unlock() }
        guard outstanding < limits.batchesInFlight else { return .full }
        outstanding += 1
        // Enqueue under the same lock to preserve the order of accepted submissions.
        queue.async {
            let result = Result { try self.persist(batch) }
            self.lock.lock()
            self.outstanding -= 1
            self.lock.unlock()
            completion(result)
        }
        return .accepted
    }

    private func fits(_ batch: ObservationArchive.Batch) -> Bool {
        func fitsText(_ string: String?) -> Bool {
            guard let string else { return true }
            return string.utf8.prefix(limits.textBytes + 1).count <= limits.textBytes
        }
        return batch.frames.count <= limits.framesPerBatch &&
            batch.clocks.count <= limits.clocksPerBatch &&
            batch.candidates.count <= limits.candidatesPerBatch &&
            batch.frames.allSatisfy { $0.joints.count <= limits.jointsPerFrame } &&
            batch.candidates.allSatisfy { fitsText($0.label) } &&
            fitsText(batch.stream.orientation) &&
            fitsText(batch.stream.cameraRevision) &&
            fitsText(batch.stream.calibrationRevision) &&
            fitsText(batch.stream.estimatorRevision)
    }
}
