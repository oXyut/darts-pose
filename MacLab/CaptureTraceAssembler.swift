import Foundation

/// Keeps only the current unsubmitted chunk. The consumer owns an emitted
/// chunk until it receives an archive write receipt.
struct CaptureTraceAssembler {
    let takeID: UUID
    private let limit: Int
    private var index = 0
    private var pending: [CaptureObservationTap.Event] = []
    private var ended = false

    init(takeID: UUID, recordsPerChunk: Int = 120) throws {
        guard (1...120).contains(recordsPerChunk) else { throw CaptureTraceArchive.Failure.invalidInput }
        self.takeID = takeID
        self.limit = recordsPerChunk
    }

    mutating func receive(_ event: CaptureObservationTap.Event) throws -> CaptureTraceArchive.Chunk? {
        guard !ended, index < 4_096 else { throw CaptureTraceArchive.Failure.invalidBoundary }
        let id: UUID
        let terminal: Bool
        switch event {
        case .began(let t, _, _), .frame(let t, _, _, _), .indeterminateSpan(let t, _, _, _): (id, terminal) = (t, false)
        case .ended(let t, _, _): (id, terminal) = (t, true)
        }
        guard id == takeID else { throw CaptureTraceArchive.Failure.invalidBoundary }
        pending.append(event)
        ended = terminal
        return pending.count >= limit || terminal ? flush() : nil
    }

    /// Preserve any evidence already seen after the source is lost. A chunk
    /// without a terminal record is recoverable evidence, never a sealed take.
    mutating func flush() -> CaptureTraceArchive.Chunk? {
        guard !pending.isEmpty else { return nil }
        let chunk = CaptureTraceArchive.Chunk(schemaVersion: 1, takeID: takeID, index: index, records: pending)
        pending.removeAll(keepingCapacity: true)
        index += 1
        return chunk
    }
}
