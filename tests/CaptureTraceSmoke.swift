import Foundation

@main enum CaptureTraceSmoke {
    static func expect(_ condition: Bool, _ name: String) throws {
        if !condition { throw NSError(domain: name, code: 1) }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = CaptureTraceArchive(root: root)
        let take = UUID(), session = UUID()
        var events: [CaptureObservationTap.Event] = []
        let tap = CaptureObservationTap { events.append($0) }
        let stamp = CaptureObservationTap.Stamp(native: .init(value: 1809, scale: 600, epoch: 2), sourceHostSeconds: nil)
        let unobserved = CaptureObservationTap.Stamp(native: nil, sourceHostSeconds: nil)
        tap.begin(take: take, session: session, orientation: "landscape")
        let slow = tap.reserve(stamp)
        let later = tap.reserve(unobserved)
        tap.resolve(later, as: .physicalDrop)
        tap.markUncertain(unobserved, .unknownCaptureDiscontinuity)
        tap.end(.interrupted)
        tap.resolve(slow, as: .noBody)
        var pack = try CaptureTraceAssembler(takeID: take, recordsPerChunk: 2)
        var chunks: [CaptureTraceArchive.Chunk] = []
        for event in events {
            if let chunk = try pack.receive(event) { chunks.append(chunk) }
        }
        try expect(chunks.map(\.index) == [0, 1, 2] && pack.flush() == nil, "not a bounded partition")
        do {
            _ = try pack.receive(events[0])
            throw NSError(domain: "stale source accepted after terminal", code: 1)
        } catch CaptureTraceArchive.Failure.invalidBoundary {}
        try archive.append(chunks[0])
        try archive.append(chunks[2])
        do {
            _ = try archive.seal(takeID: take, chunkCount: 3)
            throw NSError(domain: "missing chunk accepted", code: 1)
        } catch CaptureTraceArchive.Failure.outOfOrder {}
        let commitPath = root.appendingPathComponent("capture-trace").appendingPathComponent(take.uuidString)
            .appendingPathComponent("commit.json")
        try expect(!FileManager.default.fileExists(atPath: commitPath.path), "failed seal left a commit")
        try archive.append(chunks[1])
        let sealed = try archive.seal(takeID: take, chunkCount: 3)
        try expect(sealed.observationsIncomplete && sealed.frameCount == 2 && sealed.indeterminateSpanCount == 1
                   && sealed.indeterminateFrameCount == 1 && sealed.endReason == .interrupted, "summary erased uncertainty")
        try archive.append(chunks[1])
        let reopened = CaptureTraceArchive(root: root)
        try expect(try reopened.verify(takeID: take) == sealed, "reopen failed")
        let readBack = try (0..<3).flatMap { try reopened.chunk(takeID: take, index: $0).records }
        try expect(readBack == events, "gap or terminal events mutated")
        try expect(readBack.contains(.frame(take: take, sequence: 0, stamp: stamp, disposition: .indeterminate(.unfinishedEstimation)))
                   && readBack.contains(.indeterminateSpan(take: take, afterSequence: 1, stamp: unobserved, reason: .unknownCaptureDiscontinuity)),
                   "archive invented an unknown time or extent")
        do {
            try archive.append(.init(schemaVersion: 1, takeID: take, index: 1, records: [events[0]]))
            throw NSError(domain: "conflicting retry after seal accepted", code: 1)
        } catch CaptureTraceArchive.Failure.conflict {}

        let lost = UUID()
        var unfinished = try CaptureTraceAssembler(takeID: lost)
        _ = try unfinished.receive(.began(take: lost, session: session, orientation: "landscape"))
        guard let partial = unfinished.flush() else { throw CaptureTraceArchive.Failure.invalidInput }
        try archive.append(partial)
        do {
            _ = try archive.seal(takeID: lost, chunkCount: 1)
            throw NSError(domain: "source shutdown without end sealed", code: 1)
        } catch CaptureTraceArchive.Failure.invalidBoundary {}
        try expect(try reopened.chunk(takeID: lost, index: 0) == partial, "partial evidence lost after failed seal")
        let contradictory = UUID()
        try archive.append(.init(schemaVersion: 1, takeID: contradictory, index: 0, records: [
            .began(take: contradictory, session: session, orientation: "landscape"),
            .indeterminateSpan(take: contradictory, afterSequence: nil, stamp: unobserved, reason: .unknownCaptureDiscontinuity),
            .ended(take: contradictory, reason: .requested, observationsIncomplete: false)]))
        do {
            _ = try archive.seal(takeID: contradictory, chunkCount: 1)
            throw NSError(domain: "contradictory source terminal marked complete", code: 1)
        } catch CaptureTraceArchive.Failure.invalidBoundary {}
        let empty = UUID(), origin = events.count
        tap.begin(take: empty, session: session, orientation: "landscape")
        tap.end(.suspended)
        try expect(events.last == .ended(take: empty, reason: .suspended, observationsIncomplete: true) && events.count == origin + 2,
                   "zero observations marked complete")
        let complete = UUID()
        try archive.append(.init(schemaVersion: 1, takeID: complete, index: 0, records: [
            .began(take: complete, session: session, orientation: "landscape"),
            .frame(take: complete, sequence: 0, stamp: stamp, disposition: .noBody),
            .ended(take: complete, reason: .requested, observationsIncomplete: false)]))
        let normal = try archive.seal(takeID: complete, chunkCount: 1)
        try expect(!normal.observationsIncomplete && normal.frameCount == 1, "well-formed terminal did not seal")
        let unproven = UUID()
        try archive.append(.init(schemaVersion: 1, takeID: unproven, index: 0, records: [
            .began(take: unproven, session: session, orientation: "landscape"),
            .frame(take: unproven, sequence: 0, stamp: unobserved, disposition: .noBody),
            .ended(take: unproven, reason: .requested, observationsIncomplete: false)]))
        do {
            _ = try archive.seal(takeID: unproven, chunkCount: 1)
            throw NSError(domain: "claimed a captured outcome without native PTS", code: 1)
        } catch CaptureTraceArchive.Failure.invalidBoundary {}
        print("PASS: normal and incomplete terminals; missing chunk/end and false completeness refused; partial shutdown evidence retained; sealed immutable retry")
    }
}
