import Foundation
@main enum TraceNegotiationSmoke {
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
        let owner = try CaptureTraceOwner(applicationSupport: root, optedIn: true)
        let imported = try controller.persistVerified(to: owner, slot: "iphone")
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
