import Foundation
@main enum TraceNegotiationSmoke {
    private static func resultOfReservation(_ pump: CaptureTraceSessionPump,
                                            _ scope: CaptureTraceOwner.ReservationScope) throws {
        let finished = DispatchSemaphore(value: 0)
        var result: Result<Void, Error>?
        pump.reserve(scope) { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 5) == .success)
        try result!.get()
    }

    private static func verifyStartReservation(in root: URL) throws {
        let budget: UInt64 = 16_384
        let phoneOwner = try CaptureTraceOwner(applicationSupport: root.appendingPathComponent("phone"), optedIn: true,
            policy: .init(maxTakes: 1, maxTakeBytes: budget, maxTotalBytes: budget))
        let tabletOwner = try CaptureTraceOwner(applicationSupport: root.appendingPathComponent("tablet"), optedIn: true,
            policy: .init(maxTakes: 2, maxTakeBytes: budget, maxTotalBytes: budget))
        let macRoot = root.appendingPathComponent("mac")
        let macOwner = try CaptureTraceOwner(applicationSupport: macRoot, optedIn: true,
            policy: .init(maxTakes: 3, maxTakeBytes: budget, maxTotalBytes: budget * 2))
        let phoneSealed = DispatchSemaphore(value: 0)
        let phone = CaptureTraceSessionPump(owner: phoneOwner) { update in
            if case .ended = update { phoneSealed.signal() }
        }
        let tablet = CaptureTraceSessionPump(owner: tabletOwner) { _ in }
        let phones = Set(LabSlot.allCases)
        let session = UUID()
        let phoneEpoch = UUID(), tabletEpoch = UUID(), macEpoch = UUID()
        let first = CaptureTraceOwner.ReservationScope(session: session, take: UUID(), epoch: phoneEpoch)
        let fullTablet = CaptureTraceOwner.ReservationScope(session: UUID(), take: UUID(), epoch: tabletEpoch)
        let occupied = try tabletOwner.reserve(fullTablet)
        let tabletScope = CaptureTraceOwner.ReservationScope(session: session, take: UUID(), epoch: tabletEpoch)
        let firstConsent = LabTraceConsent(session: session, take: first.take, slot: "iphone", view: "side")
        let tabletConsent = LabTraceConsent(session: session, take: tabletScope.take, slot: "ipad", view: "front")
        let macPhone = CaptureTraceOwner.ReservationScope(session: session, take: first.take, epoch: macEpoch)
        let macTablet = CaptureTraceOwner.ReservationScope(session: session, take: tabletScope.take, epoch: macEpoch)
        let macPhoneLease = try macOwner.reserve(macPhone)
        let macTabletLease = try macOwner.reserve(macTablet)
        // The archive has a third count slot, but both byte allowances are held
        // by the same write destination and by a second owner for the same root.
        let otherMacOwner = try CaptureTraceOwner(applicationSupport: macRoot, optedIn: true,
            policy: .init(maxTakes: 3, maxTakeBytes: budget, maxTotalBytes: budget * 2))
        do {
            _ = try otherMacOwner.reserve(.init(session: UUID(), take: UUID(), epoch: macEpoch))
            preconditionFailure("Mac overcommitted byte allowance")
        } catch CaptureTraceOwner.Failure.retentionLimit {}

        var run = ThreeRun(id: session, due: 10)
        run.macPrepared = true
        var phonePreparation = LabWriterPreparation(due: 10, requiresCommit: true, observationRequired: true)
        var tabletPreparation = LabWriterPreparation(due: 10, requiresCommit: true, observationRequired: true)
        precondition(phonePreparation.finish(token: phonePreparation.token, succeeded: true, now: 8))
        precondition(tabletPreparation.finish(token: tabletPreparation.token, succeeded: true, now: 8))
        precondition(!phonePreparation.canArm && !tabletPreparation.canArm)
        try resultOfReservation(phone, first)
        do {
            _ = try phoneOwner.reserve(.init(session: UUID(), take: UUID(), epoch: phoneEpoch))
            preconditionFailure("second source take ignored the retention count")
        } catch CaptureTraceOwner.Failure.retentionLimit {}
        precondition(phonePreparation.confirmObservation(token: phonePreparation.token, now: 8.1))
        let arm = LabMessage(kind: "armed", id: session, tracePreparation: firstConsent, observationReserved: true)
        if phonePreparation.canArm, firstConsent.acceptsReservedArm(arm, session: session, slot: "iphone") {
            run.arm(.phone, id: session)
        }
        do {
            try resultOfReservation(tablet, tabletScope)
            preconditionFailure("full tablet was armed")
        } catch CaptureTraceOwner.Failure.retentionLimit {}
        let oldEndpoint = LabMessage(kind: "armed", id: session, tracePreparation: tabletConsent)
        precondition(!tabletConsent.acceptsReservedArm(oldEndpoint, session: session, slot: "ipad"))
        precondition(!run.commit(now: 9, connected: phones) && !run.fullyConfirmed)
        precondition(!phonePreparation.canStart && !tabletPreparation.canStart)

        // Abort cancels the exact source and its two Mac inbox leases.
        phone.cancelReservation(first)
        tablet.cancelReservation(tabletScope)
        try macOwner.releaseEmpty(macPhoneLease, scope: macPhone)
        try macOwner.releaseEmpty(macTabletLease, scope: macTablet)
        try tabletOwner.requireReservation(occupied, scope: fullTablet)
        try tabletOwner.releaseEmpty(occupied, scope: fullTablet)

        // A late success after the deadline cannot arm. Its cancellation is
        // queued before a retry on the same source pump.
        var late = LabWriterPreparation(due: 10, requiresCommit: true, observationRequired: true)
        precondition(late.finish(token: late.token, succeeded: true, now: 9))
        try resultOfReservation(tablet, tabletScope)
        precondition(!late.confirmObservation(token: late.token, now: 9.75) && !late.canStart)
        tablet.cancelReservation(tabletScope)

        let retryID = UUID()
        let phoneRetry = CaptureTraceOwner.ReservationScope(session: retryID, take: UUID(), epoch: UUID())
        let tabletRetry = CaptureTraceOwner.ReservationScope(session: retryID, take: UUID(), epoch: UUID())
        try resultOfReservation(phone, phoneRetry)
        try resultOfReservation(tablet, tabletRetry)
        phone.cancelReservation(first) // Late cancellation after reconnect must not touch the retry.
        let phoneRetryConsent = LabTraceConsent(session: retryID, take: phoneRetry.take, slot: "iphone", view: "side")
        precondition(!phoneRetryConsent.acceptsReservedArm(arm, session: retryID, slot: "iphone"))
        let staleCancel = LabMessage(kind: "trace-reservation-cancel", id: session, tracePreparation: firstConsent)
        precondition(firstConsent.acceptsReservationCancellation(staleCancel))
        precondition(!phoneRetryConsent.acceptsReservationCancellation(staleCancel))
        var retry = LabWriterPreparation(due: 20, requiresCommit: true, observationRequired: true)
        precondition(retry.finish(token: retry.token, succeeded: true, now: 18))
        precondition(!retry.confirmObservation(token: phonePreparation.token, now: 18))
        precondition(retry.confirmObservation(token: retry.token, now: 18.1))
        let tabletRetryConsent = LabTraceConsent(session: retryID, take: tabletRetry.take, slot: "ipad", view: "front")
        var retryRun = ThreeRun(id: retryID, due: 20)
        retryRun.macPrepared = true
        for (slot, consent) in [(LabSlot.phone, phoneRetryConsent), (.tablet, tabletRetryConsent)] {
            let reply = LabMessage(kind: "armed", id: retryID, tracePreparation: consent, observationReserved: true)
            precondition(consent.acceptsReservedArm(reply, session: retryID, slot: slot.rawValue))
            retryRun.arm(slot, id: retryID)
        }
        precondition(retryRun.commit(now: 19, connected: phones))
        precondition(retry.commit(now: 19) && retry.canStart)
        retryRun.confirm(.phone, id: retryID)
        retryRun.confirm(.tablet, id: retryID)
        precondition(retryRun.fullyConfirmed)

        // The owner allows just one take. A second allocation at first frame
        // would fail, so sealing at full capacity proves the pump reused its lease.
        phone.submit(.began(take: phoneRetry.take, session: retryID, orientation: "synthetic"), reservation: phoneRetry)
        phone.submit(.ended(take: phoneRetry.take, reason: .requested, observationsIncomplete: true), reservation: phoneRetry)
        phone.recordingFinished(success: true)
        precondition(phoneSealed.wait(timeout: .now() + 5) == .success)
        let kept = try phoneOwner.retained()
        precondition(kept.count == 1 && kept.first?.lease.takeID == phoneRetry.take && kept.first?.persistence == .sealed)
        tablet.cancelReservation(tabletRetry)
        try resultOfReservation(tablet, tabletScope) // Reacquiring proves disconnect cleanup relinquished the byte allowance.
        tablet.cancelReservation(tabletScope)
        print("PASS: retained count and byte reservation precede armed; tablet failure prevents three-device commit; old epoch and expired preparation cannot arm or cancel the retry")
    }

    static func main() throws {
        let scope = LabTraceConsent(session: UUID(), take: UUID(), slot: "iphone", view: "front")
        let nonce = UUID(), grant = UUID()
        let offer = LabTraceEnvelope(version: 1, negotiation: nonce, consent: scope, chunks: 1, grant: nil)
        let reply = LabTraceEnvelope(version: 1, negotiation: nonce, consent: scope, chunks: 1, grant: grant)
        let contact = LabMessage(kind: "trace-grant", trace: reply)
        let roundTrip = try JSONDecoder().decode(LabMessage.self, from: JSONEncoder().encode(contact))
        precondition(roundTrip.trace == reply && offer.accepts(reply))
        let other = LabTraceConsent(session: scope.session, take: scope.take, slot: "iphone", view: "side")
        precondition(!offer.accepts(.init(version: 1, negotiation: nonce, consent: other, chunks: 1, grant: grant)))
        precondition(!offer.accepts(.init(version: 1, negotiation: UUID(), consent: scope, chunks: 1, grant: grant)))
        precondition(!offer.accepts(.init(version: 1, negotiation: nonce, consent: scope, chunks: 2, grant: grant)))
        precondition(!offer.accepts(offer))
        precondition(reply.streamName(index: 0, bytes: 40) == "pt-local-trace-\(grant.uuidString)-chunk-0.json:40")
        precondition(reply.streamName(index: 1, bytes: 40) == "pt-local-trace-\(grant.uuidString)-terminal.json:40")
        precondition(reply.streamName(index: 2, bytes: 40) == nil && reply.streamName(index: 0, bytes: 4_194_305) == nil)
        let old = try JSONDecoder().decode(LabMessage.self, from: Data("{\"kind\":\"ping\"}".utf8))
        precondition(old.kind == "ping" && old.trace == nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try verifyStartReservation(in: root.appendingPathComponent("reservation-test"))
        let owner = try CaptureTraceOwner(applicationSupport: root, optedIn: true,
            policy: .init(maxTakes: 1, maxTakeBytes: 16_384, maxTotalBytes: 16_384))
        let staged = root.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        let source = CaptureTraceArchive(root: root.appendingPathComponent("source"))
        let chunk = CaptureTraceArchive.Chunk(schemaVersion: 1, takeID: scope.take, index: 0,
            records: [.began(take: scope.take, session: scope.session, orientation: "landscape"),
                      .frame(take: scope.take, sequence: 0,
                             stamp: .init(native: .init(value: 60, scale: 600, epoch: 0), sourceHostSeconds: 2),
                             disposition: .noBody),
                      .ended(take: scope.take, reason: .requested, observationsIncomplete: false)])
        try source.append(chunk)
        let terminal = try source.seal(takeID: scope.take, chunkCount: 1)
        let identity = CaptureTraceCollectionGate.TrustedReceiver(authenticated: true, peer: UUID(), epoch: UUID(), role: .front)
        let held = CaptureTraceOwner.ReservationScope(session: scope.session, take: scope.take, epoch: identity.epoch)
        let heldLease = try owner.reserve(held)
        let binding = CaptureTraceCollectionGate.Scope(session: scope.session, take: scope.take,
            peer: identity.peer, epoch: identity.epoch, role: .front, chunkCount: 1)
        var controller = try CaptureTraceReceiveController(slot: .front, receiver: identity, scope: binding,
            sourceOptIn: binding, macOptIn: binding, parent: staged, now: 1, ttl: 10,
            resourceBudget: 1024, totalBudget: 2048)
        let actualReply = LabTraceEnvelope(version: 1, negotiation: nonce, consent: scope, chunks: 1, grant: controller.grant)
        let artifacts = [try JSONEncoder().encode(chunk), try JSONEncoder().encode(terminal)]
        for (index, bytes) in artifacts.enumerated() {
            guard let wire = actualReply.streamName(index: index, bytes: bytes.count),
                  let name = wire.split(separator: ":").first,
                  let bounded = LabPeer.readTraceStream(InputStream(data: bytes), count: bytes.count,
                                                       deadline: LabClock.now + 2, cancelled: { false }) else {
                preconditionFailure("synthetic transfer could not enter the real reader")
            }
            let ticket = try controller.begin(name: String(name), advertisedLength: bytes.count, callback: identity, now: Double(index + 2))
            try controller.finish(bounded, ticket: ticket, callback: identity, now: Double(index + 2))
            precondition(controller.hasVerifiedReceipt == (index == 1))
        }
        let wrongEpoch = CaptureTraceOwner.ReservationScope(session: scope.session, take: scope.take, epoch: UUID())
        do {
            _ = try controller.persistVerified(to: owner, slot: "iphone", reservation: (heldLease, wrongEpoch))
            preconditionFailure("wrong receiver epoch spent the lease")
        } catch CaptureTraceOwner.Failure.wrongSession {}
        let imported = try controller.persistVerified(to: owner, slot: "iphone", reservation: (heldLease, held))
        precondition(imported == heldLease)
        try controller.cancel()
        let reopened = try CaptureTraceOwner(applicationSupport: root, optedIn: true, createIfMissing: false)
        let durable = try reopened.verifiedCommit(imported)
        let association = try reopened.state(imported).collection
        precondition(durable == terminal && association?.session == scope.session && association?.slot == "iphone"
                     && association?.view == "front" && association?.receiverEpoch == identity.epoch)
        try reopened.discard(imported)
        let all = try reopened.retained()
        let original = try source.verify(takeID: scope.take)
        precondition(all.isEmpty && original == terminal)
        print("PASS: exact trace consent negotiation, artifact names and legacy message decoding")
    }
}
