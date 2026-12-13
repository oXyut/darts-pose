import Foundation

@main enum CaptureTraceInspectionSmoke {
    static func expect(_ result: Bool, _ label: String) throws {
        if !result { throw NSError(domain: label, code: 1) }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = CaptureTraceArchive(root: root)
        let session = UUID(), take = UUID(), currentEpoch = UUID()
        let stamp = CaptureObservationTap.Stamp(native: .init(value: 738, scale: 600, epoch: 0), sourceHostSeconds: 11)
        let unavailable = CaptureObservationTap.Stamp(native: nil, sourceHostSeconds: nil)
        let point = CaptureObservationTap.Point(index: 13, x: 0.3, y: 0.4, z: 0, visibility: 0.8, presence: 0.9)
        try archive.append(.init(schemaVersion: 1, takeID: take, index: 0, records: [
            .began(take: take, session: session, orientation: "landscape"),
            .frame(take: take, sequence: 0, stamp: stamp, disposition: .pose([point])),
            .frame(take: take, sequence: 1, stamp: unavailable, disposition: .physicalDrop),
            .ended(take: take, reason: .requested, observationsIncomplete: false)]))
        _ = try archive.seal(takeID: take, chunkCount: 1)
        let reopened = CaptureTraceArchive(root: root)
        let good = try CaptureTraceInspection.read(archive: reopened, takeID: take)
        try expect(good.sourceFrames == 2 && good.nativeTimedFrames == 1 && good.knownPhysicalDrops == 1 &&
                   good.unknownSpans == 0 && good.poseFrames == 1 && good.hostTimedPoseFrames == 1,
                   "known dropout was confused with pose frames or unknown spans")
        let explicit = CaptureTraceInspection.Association(expectedTakeID: take, expectedSessionID: session,
                                                          receiverConnectionEpoch: currentEpoch, view: .front)
        func evidence(epoch: UUID = currentEpoch, sessionID: UUID = session, takeID: UUID = take,
                      uncertainty: Double = 0.003) -> CaptureTraceInspection.ClockEvidence {
            .init(sessionID: sessionID, takeID: takeID, connectionEpoch: epoch,
                  sourceReferenceSeconds: 11, macReferenceSeconds: 21, uncertaintySeconds: uncertainty)
        }
        try CaptureTraceInspection.requireReanalysisInput(good, association: explicit, clock: evidence())
        do {
            try CaptureTraceInspection.requireReanalysisInput(good, association: explicit, clock: evidence(epoch: UUID()))
            throw NSError(domain: "stale clock accepted", code: 1)
        } catch CaptureTraceInspection.Failure.wrongEpoch {}
        do {
            try CaptureTraceInspection.requireReanalysisInput(good, association: explicit, clock: evidence(sessionID: UUID()))
            throw NSError(domain: "other game clock accepted", code: 1)
        } catch CaptureTraceInspection.Failure.wrongSession {}
        do {
            try CaptureTraceInspection.requireReanalysisInput(good, association: explicit, clock: evidence(uncertainty: -1))
            throw NSError(domain: "invalid uncertainty accepted", code: 1)
        } catch CaptureTraceInspection.Failure.unverifiedClock {}
        do {
            let notAssigned = CaptureTraceInspection.Association(expectedTakeID: take, expectedSessionID: session,
                                                                  receiverConnectionEpoch: currentEpoch, view: nil)
            try CaptureTraceInspection.requireReanalysisInput(good, association: notAssigned, clock: evidence())
            throw NSError(domain: "orientation was treated as a role", code: 1)
        } catch CaptureTraceInspection.Failure.missingView {}

        let partial = UUID()
        try archive.append(.init(schemaVersion: 1, takeID: partial, index: 0, records: [
            .began(take: partial, session: session, orientation: "landscape"),
            .indeterminateSpan(take: partial, afterSequence: nil, stamp: unavailable, reason: .unknownCaptureDiscontinuity),
            .ended(take: partial, reason: .interrupted, observationsIncomplete: true)]))
        _ = try archive.seal(takeID: partial, chunkCount: 1)
        let note = try CaptureTraceInspection.read(archive: reopened, takeID: partial)
        try expect(note.unknownSpans == 1 && note.sourceFrames == 0 && note.observationsIncomplete,
                   "unknown-span extent was fabricated")
        let side = CaptureTraceInspection.Association(expectedTakeID: partial, expectedSessionID: session,
                                                      receiverConnectionEpoch: currentEpoch, view: .side)
        do {
            try CaptureTraceInspection.requireReanalysisInput(note, association: side, clock: evidence(takeID: partial))
            throw NSError(domain: "incomplete trace sufficient for paired analysis", code: 1)
        } catch CaptureTraceInspection.Failure.incomplete {}
        print("PASS: local Mac read-only inspection; explicit role, session and clock epoch gates; incomplete evidence stays distinguishable")
    }
}
