import Foundation

/// A synthetic admission contract. Production must construct TrustedReceiver
/// from LabPeer's authenticated callback and a local receiver epoch, never
/// from fields supplied by the incoming resource. It has no network API.
struct CaptureTraceCollectionGate {
    enum Role: String, Equatable { case front, side }

    struct TrustedReceiver: Equatable {
        let authenticated: Bool
        let peer: UUID
        let epoch: UUID
        let role: Role
    }

    struct Scope: Equatable {
        let session: UUID
        let take: UUID
        let peer: UUID
        let epoch: UUID
        let role: Role
        let chunkCount: Int
    }

    enum Artifact: Equatable { case chunk(Int), terminal }
    enum Failure: Error, Equatable {
        case noTransferConsent, wrongPeer, invalidLimits, expired, unexpectedArtifact, tooLarge
        case invalidPayload, permissionEnded, wrongReceipt, writeNotConfirmed, terminalMismatch
    }

    struct Receipt: Equatable {
        fileprivate let nonce: UUID
        fileprivate let artifact: Artifact
        fileprivate let byteCount: Int
    }

    let grant: UUID
    let scope: Scope
    private let grantedAt: Double
    private let expiresAt: Double
    private let maxResourceBytes: Int
    private let maxTotalBytes: Int
    private var lastSeen: Double
    private var totalBytes = 0
    private var nextChunk = 0
    private var pending: Receipt?
    private var allStored = false
    private var revoked = false

    /// Local logging opt-in does not grant transfer. Only exact take-specific
    /// approval at both ends opens this short-lived receive window.
    init(scope: Scope, sourceTransferConsent: Scope?, macTransferConsent: Scope?,
         receiver: TrustedReceiver, now: Double, ttl: Double,
         maxResourceBytes: Int, maxTotalBytes: Int) throws {
        guard scope == sourceTransferConsent, scope == macTransferConsent else { throw Failure.noTransferConsent }
        guard Self.matches(receiver, scope: scope) else { throw Failure.wrongPeer }
        guard now.isFinite, now >= 0, ttl.isFinite, ttl > 0, ttl <= 120,
              (now + ttl).isFinite, now + ttl > now, (1...4_096).contains(scope.chunkCount),
              maxResourceBytes > 0, maxResourceBytes <= 4 * 1_024 * 1_024,
              maxTotalBytes >= maxResourceBytes, maxTotalBytes <= 64 * 1_024 * 1_024 else {
            throw Failure.invalidLimits
        }
        self.grant = UUID()
        self.scope = scope
        self.grantedAt = now
        self.expiresAt = now + ttl
        self.lastSeen = now
        self.maxResourceBytes = maxResourceBytes
        self.maxTotalBytes = maxTotalBytes
    }

    func expectedName(for artifact: Artifact) -> String {
        let part: String
        switch artifact {
        case .chunk(let index): part = "chunk-\(index)"
        case .terminal: part = "terminal"
        }
        return "pt-local-trace-\(grant.uuidString)-" + part + ".json"
    }

    func expectsArtifact(_ name: String) -> Bool {
        guard !revoked, !allStored else { return false }
        return name == expectedName(for: nextChunk < scope.chunkCount ? .chunk(nextChunk) : .terminal)
    }

    /// Call with the measured completed resource size, not a claimed length.
    /// Permit only the next exact file, then validate its decoded identity.
    mutating func admit(name: String, byteCount: Int, receiver: TrustedReceiver, now: Double) throws -> Receipt {
        try check(receiver, now: now)
        guard !allStored, pending == nil else { throw Failure.unexpectedArtifact }
        let expected: Artifact = nextChunk < scope.chunkCount ? .chunk(nextChunk) : .terminal
        guard name == expectedName(for: expected) else { throw Failure.unexpectedArtifact }
        guard byteCount > 0, byteCount <= maxResourceBytes, byteCount <= maxTotalBytes - totalBytes
        else { throw Failure.tooLarge }
        let receipt = Receipt(nonce: UUID(), artifact: expected, byteCount: byteCount)
        pending = receipt
        return receipt
    }

    /// Decoded JSON is untrusted. In the future receiver this runs before
    /// writing to private staging. The first begin event binds the session ID.
    mutating func validateChunk(_ chunk: CaptureTraceArchive.Chunk, receipt: Receipt,
                                receiver: TrustedReceiver, now: Double) throws {
        try check(receiver, now: now)
        guard pending == receipt, case .chunk(let index) = receipt.artifact else { throw Failure.wrongReceipt }
        guard chunk.schemaVersion == 1, chunk.takeID == scope.take, chunk.index == index,
              (1...120).contains(chunk.records.count) else { throw Failure.invalidPayload }
        if index == 0 {
            guard case .began(let take, let session, _)? = chunk.records.first,
                  take == scope.take, session == scope.session else { throw Failure.invalidPayload }
        }
        for event in chunk.records {
            let take: UUID
            switch event {
            case .began(let id, _, _), .frame(let id, _, _, _),
                 .indeterminateSpan(let id, _, _, _), .ended(let id, _, _): take = id
            }
            guard take == scope.take else { throw Failure.invalidPayload }
        }
    }

    /// Validating a file does not acknowledge it. Report storage only after
    /// existing local archive verification confirms the exact typed content.
    mutating func storedChunk(_ chunk: CaptureTraceArchive.Chunk, receipt: Receipt, local: CaptureTraceArchive,
                              receiver: TrustedReceiver, now: Double) throws {
        try validateChunk(chunk, receipt: receipt, receiver: receiver, now: now)
        guard (try? local.chunk(takeID: scope.take, index: chunk.index)) == chunk else {
            throw Failure.writeNotConfirmed
        }
        nextChunk += 1
        totalBytes += receipt.byteCount
        pending = nil
    }

    mutating func validateTerminal(_ terminal: CaptureTraceArchive.Commit, receipt: Receipt,
                                   receiver: TrustedReceiver, now: Double) throws {
        try check(receiver, now: now)
        guard pending == receipt, receipt.artifact == .terminal else { throw Failure.wrongReceipt }
        guard terminal.schemaVersion == 1, terminal.takeID == scope.take, terminal.chunkCount == scope.chunkCount
        else { throw Failure.invalidPayload }
    }

    /// The receiver's independently reconstructed seal must match the declared
    /// one. A parsed terminal message alone is not a verified collection.
    mutating func storedTerminal(_ declared: CaptureTraceArchive.Commit, receipt: Receipt,
                                 local: CaptureTraceArchive, receiver: TrustedReceiver, now: Double) throws {
        try validateTerminal(declared, receipt: receipt, receiver: receiver, now: now)
        guard (try? local.verify(takeID: scope.take)) == declared else { throw Failure.terminalMismatch }
        totalBytes += receipt.byteCount
        pending = nil
        allStored = true
    }

    /// Disconnect/revoke/cancel closes this grant; it never silently rebinds.
    mutating func revoke() {
        revoked = true
        pending = nil
    }

    /// A received grant must be revoked before discard. This flag says neither
    /// that another owner deleted its copy nor that physical deletion succeeded.
    var hasVerifiedReceipt: Bool { allStored && !revoked }

    private static func matches(_ receiver: TrustedReceiver, scope: Scope) -> Bool {
        receiver.authenticated && receiver.peer == scope.peer && receiver.epoch == scope.epoch && receiver.role == scope.role
    }

    private mutating func check(_ receiver: TrustedReceiver, now: Double) throws {
        guard !revoked else { throw Failure.permissionEnded }
        guard Self.matches(receiver, scope: scope) else { throw Failure.wrongPeer }
        guard now.isFinite, now >= grantedAt, now >= lastSeen, now < expiresAt else { throw Failure.expired }
        lastSeen = now
    }
}

/// Serial receiver-side staging. The caller owns a private, backup-excluded
/// parent directory. This type neither reads a callback URL nor opens transport.
struct CaptureTracePrivateStage {
    enum Failure: Error { case terminalMismatch }
    private var gate: CaptureTraceCollectionGate
    private let archive: CaptureTraceArchive
    private let directory: URL

    init(gate: CaptureTraceCollectionGate, privateParent: URL) throws {
        self.gate = gate
        directory = Self.pendingDirectory(gate.grant, in: privateParent)
        guard !FileManager.default.fileExists(atPath: directory.path) else { throw CaptureTraceArchive.Failure.conflict }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        archive = CaptureTraceArchive(root: directory)
    }

    private static let prefix = "pending-trace-"

    static func pendingDirectory(_ grant: UUID, in parent: URL) -> URL {
        parent.appendingPathComponent(prefix + grant.uuidString, isDirectory: true)
    }

    /// At exclusive owner startup only. These directories were never published.
    /// Even a stored terminal does not make a previous process's grant current.
    static func discardUnpublishedAfterRestart(in privateParent: URL) throws -> Int {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let parent = try privateParent.resourceValues(forKeys: Set(keys))
        guard parent.isDirectory == true, parent.isSymbolicLink != true else {
            throw CaptureTraceArchive.Failure.invalidInput
        }
        var removed = 0
        for entry in try fm.contentsOfDirectory(at: privateParent, includingPropertiesForKeys: keys) {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix),
                  let grant = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  name == prefix + grant.uuidString else { continue }
            try fm.removeItem(at: entry)
            removed += 1
        }
        return removed
    }

    var hasVerifiedReceipt: Bool { gate.hasVerifiedReceipt }
    func expectsArtifact(_ name: String) -> Bool { gate.expectsArtifact(name) }

    func persistVerified(to owner: CaptureTraceOwner, slot: String,
                         reservation: (CaptureTraceOwner.Lease, CaptureTraceOwner.ReservationScope)? = nil) throws -> CaptureTraceOwner.Lease {
        guard gate.hasVerifiedReceipt else { throw CaptureTraceCollectionGate.Failure.writeNotConfirmed }
        let expected = try archive.verify(takeID: gate.scope.take)
        let lease: CaptureTraceOwner.Lease
        if let (reserved, scope) = reservation {
            guard scope.session == gate.scope.session, scope.take == gate.scope.take, scope.epoch == gate.scope.epoch else {
                throw CaptureTraceOwner.Failure.wrongSession
            }
            try owner.requireReservation(reserved, scope: scope)
            lease = reserved
        } else {
            lease = try owner.begin(takeID: gate.scope.take)
        }
        do {
            for index in 0..<expected.chunkCount {
                try owner.append(archive.chunk(takeID: lease.takeID, index: index), under: lease)
            }
            let association = CaptureTraceOwner.CollectionAssociation(session: gate.scope.session, slot: slot,
                view: gate.scope.role.rawValue, receiverEpoch: gate.scope.epoch)
            _ = try owner.end(.finished, under: lease, expectedChunks: expected.chunkCount, collection: association)
            guard try owner.verifiedCommit(lease) == expected else {
                throw CaptureTraceCollectionGate.Failure.terminalMismatch
            }
            return lease
        } catch {
            try owner.discard(lease)
            throw error
        }
    }

    func preflight(name: String, bytes: Int, receiver: CaptureTraceCollectionGate.TrustedReceiver,
                   now: Double) throws {
        var probe = gate
        _ = try probe.admit(name: name, byteCount: bytes, receiver: receiver, now: now)
    }

    /// Bytes are handed in from a bounded receiver after its own admission.
    /// The grant is spent after any decode/write/verification failure.
    mutating func store(_ bytes: Data, name: String, receiver: CaptureTraceCollectionGate.TrustedReceiver,
                        now: Double) throws {
        let receipt = try gate.admit(name: name, byteCount: bytes.count, receiver: receiver, now: now)
        do {
            let decoder = JSONDecoder()
            switch receipt.artifact {
            case .chunk:
                let chunk = try decoder.decode(CaptureTraceArchive.Chunk.self, from: bytes)
                try gate.validateChunk(chunk, receipt: receipt, receiver: receiver, now: now)
                try archive.append(chunk)
                try gate.storedChunk(chunk, receipt: receipt, local: archive, receiver: receiver, now: now)
            case .terminal:
                let terminal = try decoder.decode(CaptureTraceArchive.Commit.self, from: bytes)
                try gate.validateTerminal(terminal, receipt: receipt, receiver: receiver, now: now)
                guard try archive.seal(takeID: gate.scope.take, chunkCount: terminal.chunkCount) == terminal
                else { throw Failure.terminalMismatch }
                try gate.storedTerminal(terminal, receipt: receipt, local: archive, receiver: receiver, now: now)
            }
        } catch {
            try cancelAndDiscard()
            throw error
        }
    }

    /// A failed deletion is not reported as success. The grant stays revoked
    /// so the caller can retry deletion without accepting any more bytes.
    mutating func cancelAndDiscard() throws {
        gate.revoke()
        do { try FileManager.default.removeItem(at: directory) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
    }
}


/// One locally assigned slot, on the same serial executor as the authenticated
/// callback. No wire receiver is instantiated here.
struct CaptureTraceReceiveController {
    typealias Gate = CaptureTraceCollectionGate
    enum Failure: Error, Equatable { case staleCallback, busy, invalidLength }
    struct Ticket: Equatable {
        fileprivate let id: UUID
        fileprivate let name: String
        fileprivate let length: Int
        fileprivate let beganAt: Double
    }

    private let receiver: Gate.TrustedReceiver
    private var stage: CaptureTracePrivateStage
    private var incoming: Ticket?
    private var stopped = false

    init(slot: Gate.Role, receiver: Gate.TrustedReceiver, scope: Gate.Scope,
         sourceOptIn: Gate.Scope?, macOptIn: Gate.Scope?, parent: URL,
         now: Double, ttl: Double, resourceBudget: Int, totalBudget: Int) throws {
        guard receiver.role == slot else { throw Gate.Failure.wrongPeer }
        let gate = try Gate(scope: scope, sourceTransferConsent: sourceOptIn, macTransferConsent: macOptIn,
                            receiver: receiver, now: now, ttl: ttl, maxResourceBytes: resourceBudget,
                            maxTotalBytes: totalBudget)
        stage = try CaptureTracePrivateStage(gate: gate, privateParent: parent)
        self.receiver = receiver
        grant = gate.grant
    }

    let grant: UUID
    var hasVerifiedReceipt: Bool { !stopped && stage.hasVerifiedReceipt }
    func expectsArtifact(_ name: String) -> Bool { !stopped && stage.expectsArtifact(name) }

    mutating func begin(name: String, advertisedLength: Int,
                        callback: Gate.TrustedReceiver, now: Double) throws -> Ticket {
        guard !stopped, callback == receiver else { throw Failure.staleCallback }
        guard incoming == nil else { throw Failure.busy }
        try stage.preflight(name: name, bytes: advertisedLength, receiver: callback, now: now)
        let ticket = Ticket(id: UUID(), name: name, length: advertisedLength, beganAt: now)
        incoming = ticket
        return ticket
    }

    /// The calling stream must independently stop at this byte budget before
    /// creating Data; the advertised length is not proof of bytes received.
    mutating func finish(_ bytes: Data, ticket: Ticket, callback: Gate.TrustedReceiver, now: Double) throws {
        guard !stopped, callback == receiver, incoming == ticket else { throw Failure.staleCallback }
        incoming = nil
        do {
            guard now.isFinite, now >= ticket.beganAt else { throw Gate.Failure.expired }
            guard bytes.count == ticket.length else { throw Failure.invalidLength }
            try stage.store(bytes, name: ticket.name, receiver: callback, now: now)
        } catch {
            try cancel()
            throw error
        }
    }

    func persistVerified(to owner: CaptureTraceOwner, slot: String,
                         reservation: (CaptureTraceOwner.Lease, CaptureTraceOwner.ReservationScope)? = nil) throws -> CaptureTraceOwner.Lease {
        guard !stopped else { throw Failure.staleCallback }
        return try stage.persistVerified(to: owner, slot: slot, reservation: reservation)
    }

    mutating func disconnected(_ callback: Gate.TrustedReceiver) throws {
        guard callback == receiver else { return }
        try cancel()
    }

    mutating func cancel() throws {
        stopped = true
        incoming = nil
        try stage.cancelAndDiscard()
    }
}
