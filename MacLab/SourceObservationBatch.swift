import Foundation

/// Produces archive batches from capture-side frame outcomes. The caller
/// serializes access, records dropouts explicitly, and retains a sealed batch
/// until the archive confirms the write. A preview packet is not a source frame.
struct SourceObservationBatch {
    enum Failure: Error, Equatable {
        case invalidInput, unexpectedEpoch, unexpectedSequence, unknownClock, limitReached, sealed, empty
    }

    struct CaptureTime {
        let sourceHostSeconds: Double?
        let pts: Int64
        let timeScale: Int32
        let clockID: UUID?
    }

    enum Outcome {
        /// Empty landmarks are an observation that did not find a person.
        case observed(CaptureTime, [ObservationArchive.Joint])
        case deliberatelySkipped(CaptureTime)
        case busySkipped(CaptureTime)
        case estimatorFailed(CaptureTime)
        /// The capture source supplied a dropout. Its timestamp may be unavailable.
        case notCaptured(CaptureTime?)
    }

    let stream: ObservationArchive.Stream
    let gameID: UUID
    let batchID: UUID
    private let maxFrames: Int
    private let clocks: [ObservationArchive.Clock]
    private let clockIDs: Set<UUID>
    private var frames: [ObservationArchive.Frame] = []
    private var nextSequence: Int64
    private var sealed = false

    /// Supply the stream's next source sequence index, not the next received
    /// preview index. For a new connection epoch the caller opens a new batch.
    init(stream: ObservationArchive.Stream, gameID: UUID, batchID: UUID,
         firstSequence: Int64, clocks: [ObservationArchive.Clock], maxFrames: Int = 120) throws {
        guard firstSequence >= 0, firstSequence < Int64.max, (1...120).contains(maxFrames),
              clocks.count <= 32 else { throw Failure.invalidInput }
        guard clocks.allSatisfy({ $0.connectionEpoch == stream.connectionEpoch }) else { throw Failure.unexpectedEpoch }
        let ids = Set(clocks.map(\.id))
        guard ids.count == clocks.count else { throw Failure.invalidInput }
        self.stream = stream
        self.gameID = gameID
        self.batchID = batchID
        self.nextSequence = firstSequence
        self.clocks = clocks
        self.clockIDs = ids
        self.maxFrames = maxFrames
    }

    mutating func append(sequence: Int64, epoch: UUID, outcome: Outcome) throws {
        guard !sealed else { throw Failure.sealed }
        guard epoch == stream.connectionEpoch else { throw Failure.unexpectedEpoch }
        guard sequence == nextSequence && sequence < Int64.max else { throw Failure.unexpectedSequence }
        guard frames.count < maxFrames else { throw Failure.limitReached }
        let time: CaptureTime?, points: [ObservationArchive.Joint], status: ObservationArchive.FrameStatus
        let disposition: ObservationArchive.SourceDisposition
        switch outcome {
        case let .observed(t, joints):
            (time, points, status, disposition) = (t, joints, .observed, joints.isEmpty ? .noBody : .pose)
        case let .deliberatelySkipped(t): (time, points, status, disposition) = (t, [], .observed, .deliberateSkip)
        case let .busySkipped(t): (time, points, status, disposition) = (t, [], .observed, .busySkip)
        case let .estimatorFailed(t): (time, points, status, disposition) = (t, [], .estimatorFailed, .estimatorError)
        case let .notCaptured(t): (time, points, status, disposition) = (t, [], .notCaptured, .physicalDrop)
        }
        guard points.count <= 64, points.allSatisfy({
            $0.x.isFinite && $0.y.isFinite && ($0.z?.isFinite ?? true) &&
            ($0.visibility?.isFinite ?? true) && ($0.presence?.isFinite ?? true)
        }), Set(points.map(\.index)).count == points.count else { throw Failure.invalidInput }
        if let time {
            guard (time.sourceHostSeconds?.isFinite ?? true), time.timeScale > 0 else { throw Failure.invalidInput }
            if time.clockID != nil && time.sourceHostSeconds == nil { throw Failure.invalidInput }
            if let id = time.clockID, !clockIDs.contains(id) { throw Failure.unknownClock }
        }
        frames.append(.init(sequence: sequence, captureSourceSeconds: time?.sourceHostSeconds,
                            sourcePTS: time?.pts, sourceTimeScale: time?.timeScale, clockID: time?.clockID,
                            status: status, joints: points, sourceDisposition: disposition))
        nextSequence += 1
    }

    /// Repeated seals return the same ID and payload. A full/error response from
    /// the writer does not consume the payload or generate a new ID for a retry.
    mutating func seal() throws -> ObservationArchive.Batch {
        guard !frames.isEmpty else { throw Failure.empty }
        sealed = true
        return .init(schemaVersion: 1, gameID: gameID, id: batchID, stream: stream, clocks: clocks,
                     frames: frames, candidates: [])
    }
}
