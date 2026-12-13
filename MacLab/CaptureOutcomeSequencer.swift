import Foundation

/// Serial, bounded source-side read-ahead. Reserve a sequence at capture
/// callback arrival, before scheduling asynchronous pose inference. Late
/// completions cannot overtake earlier outcomes or leak into a new epoch.
struct CaptureOutcomeSequencer {
    enum Failure: Error, Equatable { case invalidInput, wrongEpoch, capacity, invalidTicket, alreadyResolved }

    struct Ticket: Equatable {
        let epoch: UUID
        let sequence: Int64
        fileprivate let token: UUID
    }

    enum Result {
        case pose([ObservationArchive.Joint])
        case noBody
        case deliberateSkip
        case busySkip
        case estimatorError
    }

    struct Event {
        let epoch: UUID
        let sequence: Int64
        let outcome: SourceObservationBatch.Outcome
    }

    private struct Slot {
        let ticket: Ticket
        let captureTime: SourceObservationBatch.CaptureTime?
        var outcome: SourceObservationBatch.Outcome?
    }

    let epoch: UUID
    private let capacity: Int
    private var nextIssue: Int64
    private var nextDrain: Int64
    private var slots: [Int64: Slot] = [:]

    init(epoch: UUID, firstSequence: Int64 = 0, capacity: Int = 120) throws {
        guard firstSequence >= 0, firstSequence < Int64.max, (1...120).contains(capacity) else {
            throw Failure.invalidInput
        }
        self.epoch = epoch
        self.capacity = capacity
        self.nextIssue = firstSequence
        self.nextDrain = firstSequence
    }

    mutating func captured(epoch: UUID, time: SourceObservationBatch.CaptureTime) throws -> Ticket {
        try reserve(epoch: epoch, time: time, outcome: nil)
    }

    /// Actual native drop callback, not an inferred gap in received previews.
    mutating func physicalDrop(epoch: UUID, time: SourceObservationBatch.CaptureTime?) throws {
        _ = try reserve(epoch: epoch, time: time, outcome: .notCaptured(time))
    }

    mutating func resolve(_ ticket: Ticket, with result: Result) throws {
        guard ticket.epoch == epoch else { throw Failure.wrongEpoch }
        guard var slot = slots[ticket.sequence], slot.ticket == ticket, let time = slot.captureTime else {
            throw Failure.invalidTicket
        }
        guard slot.outcome == nil else { throw Failure.alreadyResolved }
        switch result {
        case .pose(let joints):
            guard !joints.isEmpty, joints.count <= 64, Set(joints.map(\.index)).count == joints.count,
                  joints.allSatisfy({
                      $0.x.isFinite && $0.y.isFinite && ($0.z?.isFinite ?? true) &&
                      ($0.visibility?.isFinite ?? true) && ($0.presence?.isFinite ?? true)
                  })
            else { throw Failure.invalidInput }
            slot.outcome = .observed(time, joints)
        case .noBody: slot.outcome = .observed(time, [])
        case .deliberateSkip: slot.outcome = .deliberatelySkipped(time)
        case .busySkip: slot.outcome = .busySkipped(time)
        case .estimatorError: slot.outcome = .estimatorFailed(time)
        }
        slots[ticket.sequence] = slot
    }

    /// The caller owns drained events and their durability. A pending outcome
    /// stops draining; do not replace it with a synthesized frame or timestamp.
    mutating func drain() -> [Event] {
        var result: [Event] = []
        while let slot = slots[nextDrain], let outcome = slot.outcome {
            result.append(.init(epoch: epoch, sequence: nextDrain, outcome: outcome))
            slots.removeValue(forKey: nextDrain)
            nextDrain += 1
        }
        return result
    }

    private mutating func reserve(epoch: UUID, time: SourceObservationBatch.CaptureTime?,
                                  outcome: SourceObservationBatch.Outcome?) throws -> Ticket {
        guard epoch == self.epoch else { throw Failure.wrongEpoch }
        guard slots.count < capacity else { throw Failure.capacity }
        guard nextIssue < Int64.max else { throw Failure.invalidInput }
        if let time {
            guard time.timeScale > 0, time.sourceHostSeconds?.isFinite ?? true,
                  time.clockID == nil || time.sourceHostSeconds != nil else { throw Failure.invalidInput }
        }
        let ticket = Ticket(epoch: epoch, sequence: nextIssue, token: UUID())
        slots[nextIssue] = .init(ticket: ticket, captureTime: time, outcome: outcome)
        nextIssue += 1
        return ticket
    }
}
