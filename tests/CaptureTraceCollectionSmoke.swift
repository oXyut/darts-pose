import Foundation

@main enum CaptureTraceCollectionSmoke {
    typealias Gate = CaptureTraceCollectionGate

    static func require(_ flag: Bool, _ label: String) throws {
        if !flag { throw NSError(domain: label, code: 1) }
    }

    static func rejects(_ expected: Gate.Failure, _ block: () throws -> Void) throws {
        do {
            try block()
            throw NSError(domain: "unexpected successful admission", code: 1)
        } catch let actual as Gate.Failure {
            try require(actual == expected, "wrong refusal: \(actual), expected \(expected)")
        }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceRoot = root.appendingPathComponent("source")
        let targetRoot = root.appendingPathComponent("mac-private-stage")
        let sender = CaptureTraceArchive(root: sourceRoot)
        let mac = CaptureTraceArchive(root: targetRoot)
        let session = UUID(), take = UUID(), frontPeer = UUID(), epoch = UUID()
        let association = Gate.Scope(session: session, take: take, peer: frontPeer, epoch: epoch, role: .front, chunkCount: 2)
        let front = Gate.TrustedReceiver(authenticated: true, peer: frontPeer, epoch: epoch, role: .front)
        let reconnected = Gate.TrustedReceiver(authenticated: true, peer: frontPeer, epoch: UUID(), role: .front)
        let otherView = Gate.TrustedReceiver(authenticated: true, peer: frontPeer, epoch: epoch, role: .side)
        let unknown = Gate.TrustedReceiver(authenticated: false, peer: frontPeer, epoch: epoch, role: .front)
        try rejects(.noTransferConsent) {
            _ = try Gate(scope: association, sourceTransferConsent: nil, macTransferConsent: association,
                         receiver: front, now: 100, ttl: 20, maxResourceBytes: 4_000, maxTotalBytes: 30_000)
        }
        try rejects(.noTransferConsent) {
            _ = try Gate(scope: association, sourceTransferConsent: association, macTransferConsent: nil,
                         receiver: front, now: 100, ttl: 20, maxResourceBytes: 4_000, maxTotalBytes: 30_000)
        }
        func open(now: Double = 100, ttl: Double = 20) throws -> Gate {
            try Gate(scope: association, sourceTransferConsent: association, macTransferConsent: association,
                     receiver: front, now: now, ttl: ttl, maxResourceBytes: 4_000, maxTotalBytes: 30_000)
        }
        var gate = try open()
        let capture = CaptureObservationTap.Stamp(native: .init(value: 120, scale: 600, epoch: 0), sourceHostSeconds: 10.2)
        let point = CaptureObservationTap.Point(index: 13, x: 0.3, y: 0.4, z: 0, visibility: 0.9, presence: nil)
        let a = CaptureTraceArchive.Chunk(schemaVersion: 1, takeID: take, index: 0, records: [
            .began(take: take, session: session, orientation: "landscape"),
            .frame(take: take, sequence: 0, stamp: capture, disposition: .pose([point]))])
        let b = CaptureTraceArchive.Chunk(schemaVersion: 1, takeID: take, index: 1, records: [
            .ended(take: take, reason: .requested, observationsIncomplete: false)])
        try sender.append(a)
        try sender.append(b)
        let declared = try sender.seal(takeID: take, chunkCount: 2)
        let encode = JSONEncoder(), decode = JSONDecoder()
        let first = try encode.encode(a), next = try encode.encode(b), terminal = try encode.encode(declared)
        let privateParent = root.appendingPathComponent("staging-wrapper")
        let fm = FileManager.default
        try fm.createDirectory(at: privateParent, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let privateGrant = try open()
        let privatePath = CaptureTracePrivateStage.pendingDirectory(privateGrant.grant, in: privateParent)
        var staged = try CaptureTracePrivateStage(gate: privateGrant, privateParent: privateParent)
        let resource = privateGrant.expectedName(for: .chunk(0))
        try rejects(.wrongPeer) { try staged.store(first, name: resource, receiver: reconnected, now: 101) }
        try staged.store(first, name: resource, receiver: front, now: 101)
        try staged.store(next, name: privateGrant.expectedName(for: .chunk(1)), receiver: front, now: 102)
        try require(!staged.hasVerifiedReceipt, "chunks alone became a receipt")
        try staged.store(terminal, name: privateGrant.expectedName(for: .terminal), receiver: front, now: 103)
        try require(staged.hasVerifiedReceipt, "receiver readback did not produce receipt")
        try staged.cancelAndDiscard()
        try staged.cancelAndDiscard()
        try rejects(.permissionEnded) { try staged.store(first, name: resource, receiver: front, now: 104) }
        try require(!staged.hasVerifiedReceipt && !fm.fileExists(atPath: privatePath.path), "cancel left a receipt or private stage")
        let invalidGrant = try open()
        let invalidPath = CaptureTracePrivateStage.pendingDirectory(invalidGrant.grant, in: privateParent)
        var invalidStage = try CaptureTracePrivateStage(gate: invalidGrant, privateParent: privateParent)
        do {
            try invalidStage.store(Data("bad json".utf8), name: invalidGrant.expectedName(for: .chunk(0)), receiver: front, now: 101)
            throw NSError(domain: "accepted invalid JSON", code: 1)
        } catch is DecodingError {}
        try require(!invalidStage.hasVerifiedReceipt && !fm.fileExists(atPath: invalidPath.path), "invalid bytes remained staged")
        var control = try CaptureTraceReceiveController(slot: .front, receiver: front, scope: association,
            sourceOptIn: association, macOptIn: association, parent: privateParent,
            now: 100, ttl: 20, resourceBudget: 4_000, totalBudget: 30_000)
        let controlName = "pt-local-trace-\(control.grant.uuidString)-chunk-0.json"
        try rejects(.tooLarge) {
            _ = try control.begin(name: controlName, advertisedLength: 4_001, callback: front, now: 101)
        }
        let ticket = try control.begin(name: controlName, advertisedLength: first.count, callback: front, now: 101)
        do {
            try control.finish(first, ticket: ticket, callback: reconnected, now: 102)
            throw NSError(domain: "accepted stale controller callback", code: 1)
        } catch CaptureTraceReceiveController.Failure.staleCallback {}
        try control.disconnected(reconnected)
        try control.finish(first, ticket: ticket, callback: front, now: 102)
        let storedPath = CaptureTracePrivateStage.pendingDirectory(control.grant, in: privateParent)
        let stored = try CaptureTraceArchive(root: storedPath).chunk(takeID: take, index: 0)
        try require(stored == a, "reopened pending copy differs before cleanup")
        let second = try control.begin(name: "pt-local-trace-\(control.grant.uuidString)-chunk-1.json",
                                       advertisedLength: next.count, callback: front, now: 103)
        try control.disconnected(front)
        do {
            try control.finish(next, ticket: second, callback: front, now: 104)
            throw NSError(domain: "accepted completion after disconnect", code: 1)
        } catch CaptureTraceReceiveController.Failure.staleCallback {}
        try require(!fm.fileExists(atPath: storedPath.path), "disconnect retained unpublished copy")
        // Simulate orphaned bytes left by a killed process; restart never restores consent.
        let orphan = CaptureTracePrivateStage.pendingDirectory(UUID(), in: privateParent)
        try CaptureTraceArchive(root: orphan).append(a)
        let unrelated = privateParent.appendingPathComponent("published-or-unrelated")
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let removed = try CaptureTracePrivateStage.discardUnpublishedAfterRestart(in: privateParent)
        try require(removed == 1 && !fm.fileExists(atPath: orphan.path) && fm.fileExists(atPath: unrelated.path),
                    "restart did not remove only unpublished grant")
        // Both takes are landscape. Only the exact per-frame dimensions
        // determine which projected angle the same three points represent.
        let aPoint = CaptureObservationTap.Point(index: 11, x: 0.7, y: 0.6, z: 100, visibility: nil, presence: nil)
        let vertex = CaptureObservationTap.Point(index: 13, x: 0.5, y: 0.5, z: 0, visibility: nil, presence: nil)
        let bPoint = CaptureObservationTap.Point(index: 15, x: 0.4, y: 0.7, z: -100, visibility: nil, presence: nil)
        let geometryArchive = CaptureTraceArchive(root: root.appendingPathComponent("geometry"))
        // A different take with geometry must not lend it to this older take.
        let legacy = try CaptureTraceInspection.read(archive: sender, takeID: take)
        try require(legacy.imageBasisPoseFrames == 0 && legacy.timingOnlyPoseFrames == 1, "legacy geometry promoted")
        for (width, expected) in [(1920, 115.92), (1440, 103.13)] {
            let id = UUID()
            let basis = CaptureObservationTap.ImageBasis(version: 1, width: width, height: 1080, inputOrientation: "up",
                mirrored: nil, space: "mediapipe-normalized-input-xy", estimatorRevision: "synthetic-v1")
            let aligned = CaptureObservationTap.Stamp(native: capture.native, sourceHostSeconds: capture.sourceHostSeconds,
                                                      imageBasis: basis)
            let events: [CaptureObservationTap.Event] = [
                .began(take: id, session: session, orientation: "landscape"),
                .frame(take: id, sequence: 0, stamp: aligned, disposition: .pose([aPoint, vertex, bPoint])),
                .ended(take: id, reason: .requested, observationsIncomplete: false)]
            try geometryArchive.append(.init(schemaVersion: 1, takeID: id, index: 0, records: events))
            _ = try geometryArchive.seal(takeID: id, chunkCount: 1)
            let summary = try CaptureTraceInspection.read(archive: geometryArchive, takeID: id)
            let chunk = try geometryArchive.chunk(takeID: id, index: 0)
            guard case .frame(_, _, let stamp, .pose(let points)) = chunk.records[1],
                  let recovered = stamp.imageBasis, recovered == basis, recovered.mirrored == nil,
                  let angle = recovered.imagePlaneAngleDegrees(first: points[0], vertex: points[1], last: points[2]) else {
                throw NSError(domain: "missing exact same-frame geometry", code: 1)
            }
            try require(summary.imageBasisPoseFrames == 1 && summary.timingOnlyPoseFrames == 0
                        && abs(angle - expected) < 0.02, "wrong projected angle: \(angle)")
        }
        let firstName = gate.expectedName(for: .chunk(0))
        try rejects(.wrongPeer) { _ = try gate.admit(name: firstName, byteCount: first.count, receiver: unknown, now: 101) }
        try rejects(.wrongPeer) { _ = try gate.admit(name: firstName, byteCount: first.count, receiver: reconnected, now: 101) }
        try rejects(.wrongPeer) { _ = try gate.admit(name: firstName, byteCount: first.count, receiver: otherView, now: 101) }
        try rejects(.unexpectedArtifact) { _ = try gate.admit(name: "../" + firstName, byteCount: first.count, receiver: front, now: 101) }
        try rejects(.unexpectedArtifact) { _ = try gate.admit(name: "video.mov", byteCount: first.count, receiver: front, now: 101) }
        try rejects(.tooLarge) { _ = try gate.admit(name: firstName, byteCount: 4_001, receiver: front, now: 101) }

        // Separate fresh receive window for a different-session payload.
        var mismatched = try open()
        let bad = CaptureTraceArchive.Chunk(schemaVersion: 1, takeID: take, index: 0, records: [
            .began(take: take, session: UUID(), orientation: "landscape")])
        let badReceipt = try mismatched.admit(name: mismatched.expectedName(for: .chunk(0)),
                                             byteCount: encode.encode(bad).count, receiver: front, now: 102)
        try rejects(.invalidPayload) { try mismatched.validateChunk(bad, receipt: badReceipt, receiver: front, now: 102) }
        mismatched.revoke()
        try require(!FileManager.default.fileExists(atPath: targetRoot.path), "a rejected artifact reached staging")

        let receipt = try gate.admit(name: firstName, byteCount: first.count, receiver: front, now: 103)
        let firstChunk = try decode.decode(CaptureTraceArchive.Chunk.self, from: first)
        try gate.validateChunk(firstChunk, receipt: receipt, receiver: front, now: 103)
        try rejects(.writeNotConfirmed) { try gate.storedChunk(firstChunk, receipt: receipt, local: mac, receiver: front, now: 104) }
        try mac.append(firstChunk)
        try gate.storedChunk(firstChunk, receipt: receipt, local: mac, receiver: front, now: 104)
        try rejects(.unexpectedArtifact) { _ = try gate.admit(name: firstName, byteCount: first.count, receiver: front, now: 104) }
        let nextName = gate.expectedName(for: .chunk(1))
        let secondReceipt = try gate.admit(name: nextName, byteCount: next.count, receiver: front, now: 105)
        let secondChunk = try decode.decode(CaptureTraceArchive.Chunk.self, from: next)
        try gate.validateChunk(secondChunk, receipt: secondReceipt, receiver: front, now: 105)
        try mac.append(secondChunk)
        try gate.storedChunk(secondChunk, receipt: secondReceipt, local: mac, receiver: front, now: 105)
        let terminalName = gate.expectedName(for: .terminal)
        let endReceipt = try gate.admit(name: terminalName, byteCount: terminal.count, receiver: front, now: 106)
        let end = try decode.decode(CaptureTraceArchive.Commit.self, from: terminal)
        try gate.validateTerminal(end, receipt: endReceipt, receiver: front, now: 106)
        try rejects(.terminalMismatch) { try gate.storedTerminal(end, receipt: endReceipt, local: mac, receiver: front, now: 106) }
        let rebuilt = try mac.seal(takeID: take, chunkCount: 2)
        try require(rebuilt == end, "Mac reconstruction mismatch")
        let liar = CaptureTraceArchive.Commit(schemaVersion: 1, takeID: take, chunkCount: 2, frameCount: 999,
            indeterminateSpanCount: 0, indeterminateFrameCount: 0, endReason: .requested, observationsIncomplete: false)
        try rejects(.terminalMismatch) { try gate.storedTerminal(liar, receipt: endReceipt, local: mac, receiver: front, now: 106) }
        try gate.storedTerminal(end, receipt: endReceipt, local: mac, receiver: front, now: 107)
        try require(gate.hasVerifiedReceipt, "verified Mac receipt missing")
        var quota = try Gate(scope: association, sourceTransferConsent: association, macTransferConsent: association,
                             receiver: front, now: 100, ttl: 20,
                             maxResourceBytes: first.count, maxTotalBytes: first.count)
        let entireQuota = try quota.admit(name: quota.expectedName(for: .chunk(0)), byteCount: first.count,
                                          receiver: front, now: 103)
        try quota.storedChunk(firstChunk, receipt: entireQuota, local: mac, receiver: front, now: 104)
        try rejects(.tooLarge) {
            _ = try quota.admit(name: quota.expectedName(for: .chunk(1)), byteCount: next.count, receiver: front, now: 105)
        }
        let inspected = try CaptureTraceInspection.read(archive: mac, takeID: take)
        try require(inspected.sessionID == session && inspected.poseFrames == 1, "Mac replay unavailable")

        var expired = try open(ttl: 2)
        let receiptBeforeExpiry = try expired.admit(name: expired.expectedName(for: .chunk(0)),
            byteCount: first.count, receiver: front, now: 101)
        try rejects(.expired) {
            try expired.validateChunk(firstChunk, receipt: receiptBeforeExpiry, receiver: front, now: 102)
        }
        var cancelled = try open()
        let late = try cancelled.admit(name: cancelled.expectedName(for: .chunk(0)),
            byteCount: first.count, receiver: front, now: 101)
        cancelled.revoke()
        try rejects(.permissionEnded) {
            try cancelled.validateChunk(firstChunk, receipt: late, receiver: front, now: 102)
        }
        // Revocation is immediate admission control, not a filesystem receipt
        // nor proof that a remote or independently retained copy was discarded.
        gate.revoke()
        try require(!gate.hasVerifiedReceipt && FileManager.default.fileExists(atPath: targetRoot.path),
                    "revocation incorrectly reported physical deletion")
        try FileManager.default.removeItem(at: targetRoot)
        try require(!FileManager.default.fileExists(atPath: targetRoot.path) &&
                   FileManager.default.fileExists(atPath: sourceRoot.path), "discard scope conjoined separate copies")
        try rejects(.permissionEnded) {
            _ = try gate.admit(name: firstName, byteCount: first.count, receiver: front, now: 108)
        }
        print("PASS: explicit matched transfer consent; short-lived authenticated take/session/role/epoch binding; artifact cap and verification; local discard distinct from revoke")
    }
}
