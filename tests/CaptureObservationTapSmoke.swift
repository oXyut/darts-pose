import Foundation

@main enum CaptureTapSmoke {
    static func expect(_ condition: Bool, _ name: String) throws {
        if !condition { throw NSError(domain: name, code: 1) }
    }

    static func main() throws {
        var events: [CaptureObservationTap.Event] = []
        let tap = CaptureObservationTap(capacity: 2) { events.append($0) }
        let first = UUID(), next = UUID(), session = UUID()
        let stamp = CaptureObservationTap.Stamp(native: .init(value: 300, scale: 600, epoch: 2), sourceHostSeconds: nil)
        let unknown = CaptureObservationTap.Stamp(native: nil, sourceHostSeconds: nil)
        try expect(tap.reserve(stamp) == nil && events.isEmpty, "opt-in sink emitted before take")
        tap.begin(take: first, session: session, orientation: "landscape")
        let slow = tap.reserve(stamp)
        let later = tap.reserve(stamp)
        tap.resolve(later, as: .busySkip)
        try expect(events == [.began(take: first, session: session, orientation: "landscape")], "later callback escaped ordering")
        tap.markUncertain(unknown, .unknownCaptureDiscontinuity)
        try expect(tap.reserve(unknown) == nil, "read-ahead was not bounded")
        tap.end(.durationLimit)
        try expect(events == [
            .began(take: first, session: session, orientation: "landscape"),
            .indeterminateSpan(take: first, afterSequence: 1, stamp: unknown, reason: .unknownCaptureDiscontinuity),
            .indeterminateSpan(take: first, afterSequence: 1, stamp: unknown, reason: .readAheadCapacity),
            .frame(take: first, sequence: 0, stamp: stamp, disposition: .indeterminate(.unfinishedEstimation)),
            .frame(take: first, sequence: 1, stamp: stamp, disposition: .busySkip),
            .ended(take: first, reason: .durationLimit, observationsIncomplete: true)
        ], "indeterminate span inferred duration or pending inference became normal")
        tap.resolve(slow, as: .noBody)
        try expect(events.count == 6, "resolved after end")

        tap.begin(take: next, session: session, orientation: "landscape")
        let renewed = tap.reserve(stamp)
        tap.resolve(slow, as: .noBody)
        try expect(events.count == 7, "late previous take completion wrote a new frame")
        tap.resolve(renewed, as: .invalidLandmarks)
        tap.end(.requested)
        try expect(events.suffix(2) == [
            .frame(take: next, sequence: 0, stamp: stamp, disposition: .invalidLandmarks),
            .ended(take: next, reason: .requested, observationsIncomplete: false)
        ], "explicit invalid inference or normal boundary overwritten")
        try expect(CaptureObservationTap.classify(rawCount: 0, validCount: 0) == .noBody &&
                   CaptureObservationTap.classify(rawCount: 33, validCount: 32) == .invalidLandmarks &&
                   CaptureObservationTap.classify(rawCount: 33, validCount: 33) == .pose &&
                   CaptureObservationTap.classify(rawCount: 34, validCount: 33) == .invalidLandmarks,
                   "landmark classification collapsed malformed results to no-body")
        print("PASS: ordered opt-in tap, invalid/no-body distinction, unfinished take boundary, unknown spans, stale completion")
    }
}
