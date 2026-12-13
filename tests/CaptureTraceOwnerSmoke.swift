import Foundation

@main enum CaptureTraceOwnerSmoke {
    static func expect(_ condition: Bool, _ name: String) throws {
        if !condition { throw NSError(domain: name, code: 1) }
    }

    static func rows(_ id: UUID, terminal: Bool) -> CaptureTraceArchive.Chunk {
        let unknown = CaptureObservationTap.Stamp(native: nil, sourceHostSeconds: nil)
        var events: [CaptureObservationTap.Event] = [
            .began(take: id, session: nil, orientation: "landscape"),
            .indeterminateSpan(take: id, afterSequence: nil, stamp: unknown, reason: .unknownCaptureDiscontinuity)
        ]
        if terminal { events.append(.ended(take: id, reason: .interrupted, observationsIncomplete: true)) }
        return .init(schemaVersion: 1, takeID: id, index: 0, records: events)
    }

    static func main() throws {
        let fm = FileManager.default
        let appSupport = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: appSupport) }

        do {
            _ = try CaptureTraceOwner(applicationSupport: appSupport, optedIn: false)
            throw NSError(domain: "default created storage", code: 1)
        } catch CaptureTraceOwner.Failure.notOptedIn {}
        try expect(!fm.fileExists(atPath: appSupport.path), "opt-out mutated disk")
        let owner = try CaptureTraceOwner(applicationSupport: appSupport, optedIn: true)
        let privateRoot = appSupport.appendingPathComponent("PoseTrackCaptureDiagnostics")
        try expect(try privateRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true,
                   "diagnostics not excluded from backup")

        let finished = try owner.begin(takeID: UUID())
        let completeTrace = rows(finished.takeID, terminal: true)
        try owner.append(completeTrace, under: finished)
        try owner.append(completeTrace, under: finished)
        let normal = try owner.end(.finished, under: finished, expectedChunks: 1)
        try expect(normal.end == .finished && normal.persistence == .sealed && normal.observationsIncomplete == true && normal.sealProblem == nil,
                   "normal recording outcome concealed incomplete measurements")

        let failed = try owner.begin(takeID: UUID())
        let partial = rows(failed.takeID, terminal: false)
        try owner.append(partial, under: failed)
        let failure = try owner.end(.failed, under: failed, expectedChunks: 1)
        try expect(failure.end == .failed && failure.persistence == .unsealed && failure.observationsIncomplete == nil &&
                   failure.sealProblem == .incompleteOrInvalidTerminal,
                   "failed recording reported sealed")
        let cancelled = try owner.begin(takeID: UUID())
        try owner.append(rows(cancelled.takeID, terminal: true), under: cancelled)
        let cancellation = try owner.end(.cancelled, under: cancelled, expectedChunks: 1)
        try expect(cancellation.end == .cancelled && cancellation.persistence == .sealed &&
                   cancellation.observationsIncomplete == true, "cancellation was erased or reported successful")

        let reopened = try CaptureTraceOwner(applicationSupport: appSupport, optedIn: true)
        try expect(try reopened.retained().count == 3, "no catalog after reopen")
        try expect(try reopened.state(finished) == normal, "lost finished record")
        try expect(try reopened.state(failed) == failure && reopened.chunk(failed, index: 0) == partial, "lost partial failure")
        try expect(try reopened.state(cancelled) == cancellation, "lost cancellation")
        try reopened.discard(cancelled)
        do {
            _ = try reopened.chunk(cancelled, index: 0)
            throw NSError(domain: "discarded raw evidence can be replayed", code: 1)
        } catch CaptureTraceOwner.Failure.missingSession {}
        do {
            try owner.append(rows(cancelled.takeID, terminal: false), under: cancelled)
            throw NSError(domain: "late event resurrected discarded capture", code: 1)
        } catch CaptureTraceOwner.Failure.missingSession {}
        try reopened.discard(cancelled)

        let dropping = try owner.begin(takeID: UUID())
        try owner.append(rows(dropping.takeID, terminal: false), under: dropping)
        let encodedLease = try JSONEncoder().encode(dropping)
        guard let leaseObject = try JSONSerialization.jsonObject(with: encodedLease) as? [String: String],
              let name = leaseObject["localID"] else { throw CaptureTraceOwner.Failure.wrongSession }
        let dir = privateRoot.appendingPathComponent(name)
        let quarantine = privateRoot.appendingPathComponent(".discard-" + name)
        // Recover interrupted deletion, not the discarded data.
        try fm.moveItem(at: dir, to: quarantine)
        let afterInterruptedDeletion = try CaptureTraceOwner(applicationSupport: appSupport, optedIn: true)
        try expect(!fm.fileExists(atPath: quarantine.path) && !fm.fileExists(atPath: dir.path), "quarantined file was retained")
        try expect(try afterInterruptedDeletion.retained().map(\.lease).contains(dropping) == false, "discard exposed")

        // An actual path error during write must not produce a success receipt.
        let blocked = try owner.begin(takeID: UUID())
        let encodedBlock = try JSONEncoder().encode(blocked)
        guard let obj = try JSONSerialization.jsonObject(with: encodedBlock) as? [String: String],
              let blockedName = obj["localID"] else { throw CaptureTraceOwner.Failure.wrongSession }
        let obstruction = privateRoot.appendingPathComponent(blockedName).appendingPathComponent("capture-trace")
        try Data([1]).write(to: obstruction)
        let accepted: Bool
        do { try owner.append(rows(blocked.takeID, terminal: true), under: blocked); accepted = true }
        catch { accepted = false }
        try expect(try !accepted && Data(contentsOf: obstruction) == Data([1]), "trace write failure was overwritten")
        let blockedEnd = try owner.end(.failed, under: blocked, expectedChunks: 1)
        try expect(blockedEnd.persistence == .unsealed && blockedEnd.sealProblem == .filesystemOrDecodeError, "path error reported sealed")
        try owner.discard(blocked)

        let small = try CaptureTraceOwner(applicationSupport: appSupport.appendingPathComponent("quota"),
            optedIn: true, policy: .init(maxTakes: 1, maxTakeBytes: 100, maxTotalBytes: 100))
        let limited = try small.begin(takeID: UUID())
        do {
            _ = try small.begin(takeID: UUID())
            throw NSError(domain: "retention count ignored", code: 1)
        } catch CaptureTraceOwner.Failure.retentionLimit {}
        do {
            try small.append(rows(limited.takeID, terminal: true), under: limited)
            throw NSError(domain: "retention byte cap ignored", code: 1)
        } catch CaptureTraceOwner.Failure.retentionLimit {}
        try expect(try small.retained().map(\.lease) == [limited], "quota silently evicted evidence")
        print("PASS: local opt-in only; backup excluded; finish, failed write and cancellation reopen; discard and interrupted deletion; bounded retention")
    }
}
