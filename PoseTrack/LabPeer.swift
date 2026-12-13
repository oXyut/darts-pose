import AVFoundation
import CryptoKit
import Foundation
import MultipeerConnectivity
import Security

/// The diagnostics build has its own files, peer discovery and Keychain namespace.
/// Selecting this at compile time keeps the normal build's paths unchanged.
enum LabBuildScope {
#if POSE_DIAGNOSTICS_BUILD
    static let diagnostics = true
    static let countUpVerification = false
    static let service = "pose-diag-lab"
#elseif POSE_COUNTUP_VERIFICATION
    static let diagnostics = false
    static let countUpVerification = true
    static let service = "pose-game-check"
#else
    static let diagnostics = false
    static let countUpVerification = false
    static let service = "pose-sync-lab"
#endif
    static var allowsExternalAI: Bool { !diagnostics && !countUpVerification }
    static func directory(in base: URL) -> URL {
        if countUpVerification { return base.appendingPathComponent("PoseTrackCountUpVerification", isDirectory: true) }
        return diagnostics ? base.appendingPathComponent("PoseTrackDiagnostics", isDirectory: true) : base
    }
    static var documentsDirectory: URL { directory(in: .documentsDirectory) }
    static var applicationSupportDirectory: URL { directory(in: .applicationSupportDirectory) }
    static func keychainService(_ normal: String) -> String {
        if countUpVerification { return normal + ".countup-verification" }
        return diagnostics ? normal + ".diagnostics" : normal
    }
}

/// Capture-queue state for one reservation. The token distinguishes successive
/// writer jobs even if a request ID is reused.
struct LabWriterPreparation {
    let token = UUID()
    let due: Double
    let requiresCommit: Bool
    var deadline: Double { due - 0.25 }
    let observationRequired: Bool
    private var resolved = false
    private var writerReady = false
    private var observationReady = false
    private var committed = false

    init(due: Double, requiresCommit: Bool, observationRequired: Bool = false) {
        self.due = due
        self.requiresCommit = requiresCommit
        self.observationRequired = observationRequired
    }

    mutating func finish(token: UUID, succeeded: Bool, now: Double) -> Bool {
        guard self.token == token, !resolved else { return false }
        resolved = true
        writerReady = succeeded && now < deadline
        return writerReady
    }

    mutating func confirmObservation(token: UUID, now: Double) -> Bool {
        guard self.token == token, observationRequired, writerReady, now < deadline else { return false }
        observationReady = true
        return true
    }

    var canArm: Bool { writerReady && (!observationRequired || observationReady) }

    mutating func commit(now: Double) -> Bool {
        guard canArm, requiresCommit, !committed, now < due else { return false }
        committed = true
        return true
    }

    var canStart: Bool { canArm && (!requiresCommit || committed) }
}


enum LabRecordingMode: String, Codable, Equatable {
    case countUp
    case countUpEvidence

    // The Mac requests stop at 12 minutes; each writer also has its own watchdog.
    static let countUpWriterLimitSeconds: Double = 750

    static func countUpMediaLimit(_ name: String) -> Int64 {
        name.hasSuffix(".mov") ? 2_000_000_000 : 256_000_000
    }
}

struct LabMessage: Codable {
    var kind: String
    var id: UUID? = nil
    var a: Double? = nil
    var b: Double? = nil
    var c: Double? = nil
    var code: String? = nil
    var scope: String? = nil
    var publicKey: Data? = nil
    var pose: [LabLiveJoint]? = nil
    var trace: LabTraceEnvelope? = nil
    var traceIndex: Int? = nil
    var tracePreparation: LabTraceConsent? = nil
    var sourceReadiness: LabSourceReadiness? = nil
    var observationReserved: Bool? = nil
    var recordingMode: LabRecordingMode? = nil
    var analysisView: String? = nil
    var analysisStream: UUID? = nil
    var analysisConnection: UUID? = nil
    var diagnosticChallenge: UUID? = nil
    var evidenceWriterReady: Bool? = nil
    var evidenceVideoSinkVersion: Int? = nil
}

/// Read-only snapshot of choices made on the source. It never grants consent.
struct LabSourceReadiness: Codable, Equatable {
    let version: Int
    let slot: String
    let cameraReady: Bool
    let localSave: Bool
    let macTransfer: Bool
    let busy: Bool
    var diagnosticChallenge: UUID? = nil
    var evidenceWriterReady: Bool? = nil
    var ready: Bool { version == 1 && ["iphone", "ipad"].contains(slot) && cameraReady && localSave && macTransfer && !busy }
    func permits(_ consent: LabTraceConsent, session: UUID, slot: String) -> Bool {
        ready && self.slot == slot && consent.isValid && consent.session == session && consent.slot == slot
    }
}

/// Readiness can only offer a short-lived nonce. Only a matching, explicit
/// diagnostic prepare message can consume it and authorize one recording.
struct LabDiagnosticSourceGate {
    static let requestLifetime: Double = 3
    static let recordingSeconds: Double = 4
    private static let maxOffers = 8
    private static let replayWindow: Double = 180
    private static let maxRecentSessions = 1024

    struct Conditions {
        let diagnosticsBuild: Bool
        let foreground: Bool
        let cameraReady: Bool
        let idle: Bool
        var eligible: Bool { diagnosticsBuild && foreground && cameraReady && idle }
    }

    private var epoch: UUID?
    private var challenges: [UUID: Double] = [:]
    private var consumed: [UUID: Double] = [:]

    mutating func challenge(epoch: UUID?, conditions: Conditions, now: Double) -> UUID? {
        guard let epoch, conditions.eligible, now.isFinite else {
            challenges.removeAll(); return nil
        }
        if self.epoch != epoch {
            self.epoch = epoch
            challenges.removeAll()
        }
        consumed = consumed.filter { now - $0.value < Self.replayWindow }
        challenges = challenges.filter { now >= $0.value && now - $0.value < Self.requestLifetime }
        guard challenges.count < Self.maxOffers, consumed.count < Self.maxRecentSessions else { return nil }
        let nonce = UUID()
        challenges[nonce] = now
        return nonce
    }

    mutating func claim(_ message: LabMessage, epoch: UUID?, slot: String,
                        conditions: Conditions, now: Double) -> LabTraceConsent? {
        guard conditions.eligible, let epoch, epoch == self.epoch,
              message.kind == "diagnostic-prepare", let session = message.id,
              consumed[session] == nil, consumed.count < Self.maxRecentSessions,
              let due = message.a, now.isFinite, due - now > 0.25, due - now <= 5,
              let nonce = message.diagnosticChallenge, let issued = challenges[nonce],
              now >= issued, now - issued < Self.requestLifetime,
              let consent = message.tracePreparation, consent.isValid, consent.session == session,
              consent.slot == slot else { return nil }
        challenges.removeAll()
        consumed[session] = now
        return consent
    }

    mutating func invalidateChallenges() { challenges.removeAll() }
}

/// Mac-local freshness and authenticated connection binding. The nonce is
/// single-use and a previous connection's reply cannot enable the next take.
struct LabSourceReadinessGate {
    private struct Request { let nonce: UUID; let epoch: UUID; let sent: Double }
    private struct Reply { let value: LabSourceReadiness; let epoch: UUID; let received: Double }
    private var requests: [String: Request] = [:]
    private var replies: [String: Reply] = [:]
    static let lifetime: Double = 3
    mutating func query(slot: String, epoch: UUID, now: Double) -> UUID {
        let nonce = UUID(); requests[slot] = .init(nonce: nonce, epoch: epoch, sent: now); return nonce
    }
    @discardableResult
    mutating func accept(_ value: LabSourceReadiness, nonce: UUID, slot: String, epoch: UUID, now: Double) -> Bool {
        guard value.version == 1, value.slot == slot, let request = requests[slot],
              request.nonce == nonce, request.epoch == epoch, now.isFinite, request.sent.isFinite,
              now >= request.sent, now - request.sent <= Self.lifetime else { return false }
        requests.removeValue(forKey: slot)
        replies[slot] = .init(value: value, epoch: epoch, received: now); return true
    }
    func snapshot(slot: String, epoch: UUID, now: Double) -> LabSourceReadiness? {
        guard let reply = replies[slot], reply.epoch == epoch, now.isFinite,
              now >= reply.received, now - reply.received <= Self.lifetime else { return nil }
        return reply.value
    }
    mutating func invalidate(_ slot: String) { requests.removeValue(forKey: slot); replies.removeValue(forKey: slot) }
}

struct LabTraceConsent: Codable, Equatable {
    let session: UUID
    let take: UUID
    let slot: String
    let view: String
    var isValid: Bool { (slot == "iphone" || slot == "ipad") && (view == "front" || view == "side") }
    func acceptsPrepared(_ reply: Self?, session: UUID, slot: String) -> Bool {
        isValid && self.session == session && self.slot == slot && reply == self
    }
}

extension LabTraceConsent {
    func acceptsReservedArm(_ reply: LabMessage, session: UUID, slot: String) -> Bool {
        reply.kind == "armed" && reply.id == session && reply.observationReserved == true
            && acceptsPrepared(reply.tracePreparation, session: session, slot: slot)
    }

    func acceptsReservationCancellation(_ message: LabMessage) -> Bool {
        isValid && message.kind == "trace-reservation-cancel"
            && message.id == session && message.tracePreparation == self
    }
}

struct LabTraceEnvelope: Codable, Equatable {
    let version: Int
    let negotiation: UUID
    let consent: LabTraceConsent
    let chunks: Int
    let grant: UUID?
    var isValid: Bool { version == 1 && consent.isValid && (1...4_096).contains(chunks) }

    func accepts(_ reply: Self) -> Bool {
        isValid && reply.isValid && grant == nil && reply.grant != nil
            && negotiation == reply.negotiation && consent == reply.consent && chunks == reply.chunks
    }

    func acceptsRejection(_ reply: Self, activeGrant: Self?) -> Bool {
        guard isValid, grant == nil, reply.isValid else { return false }
        if let activeGrant { return accepts(activeGrant) && reply == activeGrant }
        return reply == self
    }

    func streamName(index: Int, bytes: Int) -> String? {
        guard isValid, let grant, (0...chunks).contains(index), (1...4 * 1_024 * 1_024).contains(bytes)
        else { return nil }
        let part = index == chunks ? "terminal" : "chunk-\(index)"
        return "pt-local-trace-\(grant.uuidString)-\(part).json:\(bytes)"
    }
}

#if os(macOS) && POSE_TRACE_RECEIVER
/// One authenticated peer's receive preparation and reserved archive destination.
struct CaptureTraceInbox {
    let consent: LabTraceConsent
    let scope: CaptureTraceOwner.ReservationScope
    private let owner: CaptureTraceOwner
    private let lease: CaptureTraceOwner.Lease
    private let parent: URL

    init(consent: LabTraceConsent, epoch: UUID, parent: URL, owner: CaptureTraceOwner) throws {
        guard consent.isValid else { throw CaptureTraceCollectionGate.Failure.noTransferConsent }
        self.consent = consent
        self.parent = parent
        self.owner = owner
        scope = .init(session: consent.session, take: consent.take, epoch: epoch)
        lease = try owner.reserve(scope)
    }

    func claim(_ offer: LabTraceEnvelope, receiver: CaptureTraceCollectionGate.TrustedReceiver,
               now: Double) throws -> CaptureTraceReceiveController? {
        guard offer.isValid, offer.grant == nil, offer.consent == consent, receiver.authenticated,
              receiver.epoch == scope.epoch, receiver.role.rawValue == consent.view else { return nil }
        let binding = CaptureTraceCollectionGate.Scope(session: scope.session, take: scope.take,
            peer: receiver.peer, epoch: scope.epoch, role: receiver.role, chunkCount: offer.chunks)
        do {
            try owner.requireReservation(lease, scope: scope)
            return try CaptureTraceReceiveController(slot: receiver.role, receiver: receiver, scope: binding,
                sourceOptIn: binding, macOptIn: binding, parent: parent, now: now,
                ttl: 120, resourceBudget: 4 * 1024 * 1024, totalBudget: 64 * 1024 * 1024)
        } catch {
            try releaseEmpty()
            throw error
        }
    }

    func finalize(_ receiver: CaptureTraceReceiveController) throws {
        _ = try receiver.persistVerified(to: owner, slot: consent.slot, reservation: (lease, scope))
    }

    func releaseEmpty() throws {
        try owner.releaseEmpty(lease, scope: scope)
    }
}
#endif

struct LabLiveJoint: Codable {
    let i: Int
    let x,y: Float
    let v: Float?
    let p: Float?
    static let allowed: Set<Int> = [11,12,13,14,15,16]
    var valid:Bool {
        Self.allowed.contains(i) && x.isFinite && y.isFinite &&
        (-2...3).contains(x) && (-2...3).contains(y) &&
        (v.map{ $0.isFinite && (0...1).contains($0) } ?? true) &&
        (p.map{ $0.isFinite && (0...1).contains($0) } ?? true)
    }
}

enum LabClock {
    static func captureHostTime(_ pts: CMTime,clock: CMClock?) -> Double? {
        guard pts.isNumeric, let clock else { return nil }
        let result = CMSyncConvertTime(pts,from:clock,to:CMClockGetHostTimeClock())
        return result.isNumeric && result.seconds.isFinite ? result.seconds : nil
    }
    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    // NTP-style estimate: remote minus local, and network round-trip excluding remote processing.
    static func estimate(_ t0: Double, _ t1: Double, _ t2: Double, _ t3: Double) -> (offset: Double, rtt: Double)? {
        let rtt = (t3 - t0) - (t2 - t1)
        guard [t0,t1,t2,t3,rtt].allSatisfy({ $0.isFinite }), t3 >= t0, t2 >= t1, rtt >= 0, rtt < 0.25 else { return nil }
        return (((t1-t0)+(t2-t3))/2, rtt)
    }
}

// One high-entropy credential per local app and remote role. Never put it in discovery or logs.
enum LabTrust {
    private static let service = LabBuildScope.keychainService("net.posetrack.threeview.remembered-peer")

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
         kSecAttrAccount as String:account, kSecAttrSynchronizable as String:kCFBooleanFalse as Any]
    }
    static func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var data: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &data) == errSecSuccess,
              let data = data as? Data, let key = String(data:data,encoding:.utf8),
              key.count == 64, key.allSatisfy({ "0123456789ABCDEF".contains($0) }) else { return nil }
        return key
    }
    static func save(_ key: String, account: String) -> Bool {
        let q = query(account)
        let data = Data(key.utf8)
        let updated = SecItemUpdate(q as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var item = q
        item[kSecValueData as String] = data
        #if os(iOS)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        return SecItemAdd(item as CFDictionary,nil) == errSecSuccess
    }
    static func forget(_ account: String) -> Bool {
        let result = SecItemDelete(query(account) as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }

    static func matches(_ supplied:String?, _ expected:String) -> Bool {
        guard let supplied, supplied.utf8.count == expected.utf8.count else { return false }
        return zip(supplied.utf8,expected.utf8).reduce(UInt8.zero) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func proof(secret:String, label:String, scope:String, nonce:UUID, names:[String],
                      mobile:Data?, mac:Data?) -> String {
        let fields = ["pose-remember-v1",label,scope,nonce.uuidString] + names
        let keys = [mobile,mac].map { $0?.base64EncodedString() ?? "-" }
        let material = Data((fields + keys).joined(separator:"|").utf8)
        return HMAC<SHA256>.authenticationCode(for:material,using:SymmetricKey(data:Data(secret.utf8)))
            .map { String(format:"%02x",$0) }.joined()
    }
    static func derive(_ local:Curve25519.KeyAgreement.PrivateKey, _ remote:Data, code:String,
                       scope:String, nonce:UUID) throws -> String {
        let shared = try local.sharedSecretFromKeyAgreement(with:Curve25519.KeyAgreement.PublicKey(rawRepresentation:remote))
        let key = shared.hkdfDerivedSymmetricKey(using:SHA256.self,salt:Data(code.utf8),
            sharedInfo:Data(("pose-remember-v1|" + scope + "|" + nonce.uuidString).utf8),outputByteCount:32)
        return key.withUnsafeBytes { $0.map { String(format:"%02X",$0) }.joined() }
    }
}

enum LabMessageRoute {
    static func isTraceNegotiation(_ kind: String) -> Bool { kind.hasPrefix("trace-") }
}

enum LabResourceRoute {
    /// Reserved even with live trace receiving disabled. Never pass these
    /// resource names to the legacy MOV / landmarks / run.json handler.
    static func isReservedTrace(_ name: String) -> Bool {
        name.lowercased().hasPrefix("pt-local-trace-")
    }
}

final class LabPeer: NSObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    private let service = LabBuildScope.service
    private var identity = MCPeerID(displayName: "PoseLab-" + UUID().uuidString)
    private lazy var link = MCSession(peer: identity, securityIdentity: nil, encryptionPreference: .required)
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var attempt: MCPeerID?
    private var pairing = ""
    private var nonce: UUID?
    private var peer: MCPeerID?
    private var scope: String?
    private var account: String?
    private var reconnecting = false
    private var secureHandshake = false
    private var exchange: Curve25519.KeyAgreement.PrivateKey?
    private var newKey: String?
    private var sessionDeadline = UUID()
    private func trustProof(_ label:String, _ nonce:UUID, _ p:MCPeerID,
                            mobile:Data? = nil, mac:Data? = nil, secret:String? = nil) -> String {
        let names = isHost ? [identity.displayName,p.displayName] : [p.displayName,identity.displayName]
        return LabTrust.proof(secret:secret ?? pairing,label:label,scope:scope ?? "",nonce:nonce,names:names,mobile:mobile,mac:mac)
    }
    private func authenticated(_ p:MCPeerID) {
        advertiser?.stopAdvertisingPeer(); browser?.stopBrowsingForPeers()
        peer = p; authenticatedResourceEpoch = UUID(); pairing = ""; exchange = nil; newKey = nil
#if os(macOS) && POSE_TRACE_RECEIVER
        authenticatedTracePeerID = UUID()
#endif
        onReady?(true)
    }
    private func reject() {
        reset(); onReady?(false)
        onError?("この端末の接続を確認できませんでした。必要なら登録を解除してやり直してください。")
    }
    private func token(_ role: String, _ nonce: UUID, to p: MCPeerID) -> String {
        let names = isHost ? [identity.displayName,p.displayName] : [p.displayName,identity.displayName]
        let material = ([role,nonce.uuidString] + names).joined(separator:"|")
        return HMAC<SHA256>.authenticationCode(for:Data(material.utf8),using:SymmetricKey(data:Data(pairing.utf8)))
            .map { String(format:"%02x",$0) }.joined()
    }
    private var lookup: String {
        SHA256.hash(data:Data(("pose-sync|" + pairing).utf8)).prefix(8).map { String(format:"%02x",$0) }.joined()
    }
    var isAuthenticated:Bool { peer != nil }
    var onReady: ((Bool) -> Void)?
    var onDiscovery: (() -> Void)?
    var onMessage: ((LabMessage) -> Void)?
    var onError: ((String) -> Void)?
    var onPreview: ((Data) -> Void)?
    private static let previewMagic = Data("PTPV1".utf8)
    static let previewLimit = 48 * 1024
    // Called synchronously on the main thread while the temporary resource is still valid.
    private(set) var authenticatedResourceEpoch: UUID?
    var registeredAuthenticatedEpoch: UUID? {
        guard secureHandshake, account != nil, peer != nil else { return nil }
        return authenticatedResourceEpoch
    }
    var onFile: ((String, URL) -> Void)?
    private var isHost = false
    private var tracePreparation: (LabTraceConsent, Double)?
#if os(macOS) && POSE_TRACE_RECEIVER
    private var traceStream: TraceStreamState?
    private var traceInbox: CaptureTraceInbox?
    var onTraceStored: (() -> Void)?
    private var traceInboxGrant: LabTraceEnvelope?
    private var traceInboxIndex = 0

    /// Prepare both the staging route and an exact destination lease.
    func prepareTraceInbox(consent: LabTraceConsent, privateParent: URL, owner: CaptureTraceOwner) -> Bool {
        guard isHost, traceStream == nil, traceInbox == nil,
              let epoch = authenticatedResourceEpoch, prepareTrace(consent) else { return false }
        let inbox: CaptureTraceInbox
        do { inbox = try CaptureTraceInbox(consent: consent, epoch: epoch, parent: privateParent, owner: owner) }
        catch { tracePreparation = nil; return false }
        traceInbox = inbox
        // Includes scheduled start, recording and the receive interval.
        DispatchQueue.main.asyncAfter(deadline: .now() + 160) { [weak self] in
            self?.closeTraceInbox(scope: inbox.scope)
        }
        return true
    }

    func cancelTraceInbox(session: UUID) {
        guard let inbox = traceInbox, inbox.scope.session == session else { return }
        closeTraceInbox(scope: inbox.scope)
    }

    private func closeTraceInbox(scope: CaptureTraceOwner.ReservationScope, rejected: LabTraceEnvelope? = nil) {
        guard traceInbox?.scope == scope else { return }
        if let rejected { _ = send(.init(kind: "trace-rejected", trace: rejected)) }
        do { try discardTraceReceive() }
        catch { onError?("観測ログの受け入れ予約を解放できませんでした。") }
    }
    private let traceStreamWorker = DispatchQueue(label: "posetrack.trace.stream")
    private(set) var authenticatedTracePeerID: UUID?

    private final class TraceStreamState {
        let receiver: CaptureTraceCollectionGate.TrustedReceiver
        var controller: CaptureTraceReceiveController
        private let lock = NSLock()
        private var ended = false

        init(receiver: CaptureTraceCollectionGate.TrustedReceiver, controller: CaptureTraceReceiveController) {
            self.receiver = receiver
            self.controller = controller
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return ended
        }

        func cancel() throws {
            lock.lock(); ended = true; lock.unlock()
            try controller.cancel()
        }
    }

    private func armTraceReceive(_ inbox: CaptureTraceInbox, offer: LabTraceEnvelope,
                                 receiver: CaptureTraceCollectionGate.TrustedReceiver) throws -> UUID? {
        precondition(Thread.isMainThread)
        guard traceInbox?.scope == inbox.scope, traceStream == nil,
              let controller = try inbox.claim(offer, receiver: receiver, now: LabClock.now) else { return nil }
        let pending = TraceStreamState(receiver: receiver, controller: controller)
        traceStream = pending
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self, weak pending] in
            guard let self, let pending, self.traceStream === pending else { return }
            self.closeTraceInbox(scope: inbox.scope, rejected: self.traceInboxGrant)
        }
        return controller.grant
    }

    func discardTraceReceive() throws {
        precondition(Thread.isMainThread)
        let stream = traceStream
        traceStream = nil
        traceInboxGrant = nil
        traceInboxIndex = 0
        tracePreparation = nil
        let stage = Result { try stream?.cancel() }
        try traceInbox?.releaseEmpty()
        traceInbox = nil
        _ = try stage.get()
    }

    private func handleTraceStream(_ stream: InputStream, name: String, from p: MCPeerID, session: MCSession) {
        // The suffix is a declared size, not permission or proof of received bytes.
        guard name.utf8.count <= 128, let separator = name.lastIndex(of: ":") else { stream.close(); return }
        let artifact = String(name[..<separator])
        let suffix = name[name.index(after: separator)...]
        guard LabResourceRoute.isReservedTrace(artifact) else { stream.close(); return }
        DispatchQueue.main.async {
            guard session === self.link, self.isHost, self.peer == p,
                  let state = self.traceStream, !state.isCancelled, let inbox = self.traceInbox,
                  let grant = self.traceInboxGrant, state.controller.expectsArtifact(artifact),
                  self.authenticatedResourceEpoch == state.receiver.epoch,
                  self.authenticatedTracePeerID == state.receiver.peer else {
                stream.close(); return
            }
            let ticket: CaptureTraceReceiveController.Ticket
            let count: Int
            do {
                if suffix.utf8.count <= 7, let parsed = Int(suffix), String(parsed) == suffix {
                    count = parsed
                } else {
                    count = -1
                }
                ticket = try state.controller.begin(name: artifact, advertisedLength: count,
                                                    callback: state.receiver, now: LabClock.now)
            } catch CaptureTraceReceiveController.Failure.busy {
                stream.close()
                return
            } catch {
                stream.close()
                self.closeTraceInbox(scope: inbox.scope, rejected: grant)
                return
            }
            self.traceStreamWorker.async {
                let bytes = Self.readTraceStream(stream, count: count, deadline: LabClock.now + 15,
                                                 cancelled: { state.isCancelled })
                DispatchQueue.main.async {
                    guard session === self.link, self.peer == p, self.traceStream === state, !state.isCancelled,
                          self.traceInbox?.scope == inbox.scope,
                          self.authenticatedResourceEpoch == state.receiver.epoch,
                          self.authenticatedTracePeerID == state.receiver.peer else { return }
                    do {
                        guard let bytes else { throw CaptureTraceReceiveController.Failure.invalidLength }
                        try state.controller.finish(bytes, ticket: ticket, callback: state.receiver, now: LabClock.now)
                        let index = self.traceInboxIndex
                        self.traceInboxIndex += 1
                        let final = state.controller.hasVerifiedReceipt
                        if final {
                            try inbox.finalize(state.controller)
                            // The archive owns the now-sealed copy, even if the ACK fails.
                            self.traceInbox = nil
                        }
                        let kind = final ? "trace-verified" : "trace-staged"
                        let acknowledged = self.send(.init(kind: kind, trace: grant, traceIndex: index))
                        if final {
                            do { try self.discardTraceReceive() }
                            catch { self.onError?("観測ログの一時ファイルを破棄できませんでした。") }
                            self.onTraceStored?()
                        } else if !acknowledged {
                            self.closeTraceInbox(scope: inbox.scope)
                        }
                    } catch {
                        self.closeTraceInbox(scope: inbox.scope, rejected: grant)
                    }
                }
            }
        }
    }

    private final class TraceInputDelegate: NSObject, StreamDelegate {}

    static func readTraceStream(_ stream: InputStream, count: Int, deadline: Double, cancelled: () -> Bool) -> Data? {
        guard (1...4 * 1024 * 1024).contains(count) else { stream.close(); return nil }
        let loop = RunLoop.current
        let delegate = TraceInputDelegate()
        stream.delegate = delegate
        stream.schedule(in: loop, forMode: .default)
        stream.open()
        defer {
            stream.close()
            stream.remove(from: loop, forMode: .default)
            stream.delegate = nil
            withExtendedLifetime(delegate) {}
        }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while !cancelled(), LabClock.now < deadline {
            switch stream.streamStatus {
            case .atEnd: return bytes.count == count ? bytes : nil
            case .error, .closed, .notOpen: return nil
            default: break
            }
            guard stream.hasBytesAvailable else {
                _ = loop.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
                continue
            }
            // At most one extra byte is ever read, only to detect an overrun.
            let cap = min(buffer.count, count - bytes.count + 1)
            let read = stream.read(&buffer, maxLength: cap)
            if read < 0 || read > count - bytes.count { return nil }
            if read == 0 { return bytes.count == count && !cancelled() ? bytes : nil }
            bytes.append(contentsOf: buffer.prefix(read))
        }
        return nil
    }
#endif

    private func prepareTrace(_ consent: LabTraceConsent) -> Bool {
        precondition(Thread.isMainThread)
        guard secureHandshake, peer != nil, authenticatedResourceEpoch != nil, scope == consent.slot,
              consent.isValid, (tracePreparation?.1 ?? -.infinity) <= LabClock.now else { return false }
        tracePreparation = (consent, LabClock.now + 60 * 60)
        return true
    }

    private func receiveTraceNegotiation(_ message: LabMessage) {
        guard secureHandshake, let connection = authenticatedResourceEpoch,
              let (consent, deadline) = tracePreparation, LabClock.now < deadline else { return }
#if os(macOS) && POSE_TRACE_RECEIVER
        if isHost, let inbox = traceInbox, inbox.scope.epoch == connection,
           consent.acceptsReservationCancellation(message) {
            closeTraceInbox(scope: inbox.scope)
            return
        }
#endif
        guard let payload = message.trace, payload.isValid, payload.consent == consent else { return }
#if os(macOS) && POSE_TRACE_RECEIVER
        guard isHost, let inbox = traceInbox, inbox.scope.epoch == connection else { return }
        if message.kind == "trace-cancel", let active = traceInboxGrant, payload.accepts(active) {
            closeTraceInbox(scope: inbox.scope)
            return
        }
        guard message.kind == "trace-offer", payload.grant == nil, traceStream == nil,
              let source = authenticatedTracePeerID,
              let slot = CaptureTraceCollectionGate.Role(rawValue: consent.view) else { return }
        let receiver = CaptureTraceCollectionGate.TrustedReceiver(authenticated: true, peer: source,
                                                                  epoch: connection, role: slot)
        do {
            guard let grant = try armTraceReceive(inbox, offer: payload, receiver: receiver) else { return }
            let reply = LabTraceEnvelope(version: 1, negotiation: payload.negotiation, consent: consent,
                                         chunks: payload.chunks, grant: grant)
            traceInboxGrant = reply
            if !send(.init(kind: "trace-grant", trace: reply)) { closeTraceInbox(scope: inbox.scope) }
        } catch {
            closeTraceInbox(scope: inbox.scope, rejected: payload)
            onError?("観測ログの受け入れを準備できませんでした。")
        }
#elseif os(iOS)
        guard !isHost else { return }
        if message.kind == "trace-rejected", let offer = traceOffer,
           offer.acceptsRejection(payload, activeGrant: traceGrant) {
            onTraceRejected?()
        } else if message.kind == "trace-grant", traceGrant == nil,
           let traceOffer, traceOffer.accepts(payload) {
            traceGrant = payload
            onTraceSendReady?()
        } else if payload == traceGrant, let index = message.traceIndex, index == traceAwaitingIndex {
            guard (message.kind == "trace-staged" && index < payload.chunks)
                || (message.kind == "trace-verified" && index == payload.chunks) else { return }
            traceAcknowledged = true
            finishTraceArtifactIfReady()
        }
#endif
    }

#if os(iOS)
    private var traceOffer: LabTraceEnvelope?
    private var traceGrant: LabTraceEnvelope?
    private var traceNextIndex = 0
    private var traceSender: TraceWriter?
    private var traceAwaitingIndex: Int?
    private var traceAcknowledged = false
    private var traceBytesSent = 0
    var onTraceSendReady: (() -> Void)?
    var onTraceFinished: (() -> Void)?
    var onTraceRejected: (() -> Void)?

    /// This permission is separate from local capture diagnostics.
    func prepareTraceSend(consent: LabTraceConsent) -> Bool {
        guard !isHost, traceSender == nil, traceOffer == nil else { return false }
        tracePreparation = nil
        return prepareTrace(consent)
    }

    func cancelPreparedTraceSend() {
        precondition(Thread.isMainThread)
        if let (consent, _) = tracePreparation {
            _ = send(.init(kind: "trace-reservation-cancel", id: consent.session, tracePreparation: consent))
        }
        if let offer = traceOffer { _ = send(.init(kind: "trace-cancel", trace: offer)) }
        traceSender?.stop()
        traceSender = nil; traceOffer = nil; traceGrant = nil; tracePreparation = nil
        traceNextIndex = 0; traceAwaitingIndex = nil; traceAcknowledged = false; traceBytesSent = 0
    }

    /// Called after the archive seals, since the number of chunks is then known.
    func offerPreparedTrace(consent: LabTraceConsent, chunks: Int) -> Bool {
        guard !isHost, traceOffer == nil, let (prepared, deadline) = tracePreparation,
              prepared == consent, LabClock.now < deadline else { return false }
        let offer = LabTraceEnvelope(version: 1, negotiation: UUID(), consent: consent, chunks: chunks, grant: nil)
        guard offer.isValid else { return false }
        traceOffer = offer
        // Preparation can span a practice game. The short transport clock
        // starts only after the matched capture has sealed and is offered.
        tracePreparation = (consent, min(deadline, LabClock.now + 120))
        if send(.init(kind: "trace-offer", trace: offer)) { return true }
        traceOffer = nil
        return false
    }

    /// This completion means the local stream was written, not that Mac kept a copy.
    @discardableResult
    func sendPreparedTrace(_ bytes: Data, take: UUID, index: Int, written: @escaping (Bool) -> Void) -> Bool {
        precondition(Thread.isMainThread)
        guard !isHost, traceSender == nil, traceAwaitingIndex == nil, traceNextIndex == index,
              bytes.count <= 64 * 1024 * 1024 - traceBytesSent,
              let peer, let grant = traceGrant, grant.consent.take == take, let epoch = authenticatedResourceEpoch,
              let (consent, deadline) = tracePreparation, consent == grant.consent, LabClock.now < deadline,
              let name = grant.streamName(index: index, bytes: bytes.count),
              let output = try? link.startStream(withName: name, toPeer: peer) else { return false }
        let writer = TraceWriter(stream: output, bytes: bytes, deadline: min(deadline, LabClock.now + 15))
        traceSender = writer
        traceAwaitingIndex = index
        traceAcknowledged = false
        writer.start { [weak self, weak writer] ok in
            guard let self, let writer, self.traceSender === writer,
                  self.authenticatedResourceEpoch == epoch else { return }
            self.traceSender = nil
            if ok { self.traceBytesSent += bytes.count }
            else { self.traceGrant = nil; self.tracePreparation = nil; self.traceAwaitingIndex = nil }
            written(ok)
            if ok { self.finishTraceArtifactIfReady() }
        }
        return true
    }

    private func finishTraceArtifactIfReady() {
        guard traceSender == nil, traceAcknowledged, let index = traceAwaitingIndex, let grant = traceGrant else { return }
        traceAcknowledged = false
        traceAwaitingIndex = nil
        traceNextIndex = index + 1
        if index < grant.chunks { onTraceSendReady?() }
        else {
            traceGrant = nil; traceOffer = nil; tracePreparation = nil; traceNextIndex = 0; traceBytesSent = 0
            onTraceFinished?()
        }
    }

    /// Delegate events drive the write loop on the main run loop. Each event
    /// passes at most 16 KiB to the existing authenticated MCSession stream.
    private final class TraceWriter: NSObject, StreamDelegate {
        let stream: OutputStream
        let bytes: Data
        let deadline: Double
        var offset = 0
        var completion: ((Bool) -> Void)?
        init(stream: OutputStream, bytes: Data, deadline: Double) {
            self.stream = stream; self.bytes = bytes; self.deadline = deadline
        }
        func start(_ completion: @escaping (Bool) -> Void) {
            self.completion = completion
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - LabClock.now)) { [weak self] in self?.finish(false) }
        }
        func stop() { completion = nil; close() }
        private func close() {
            stream.close()
            stream.remove(from: .main, forMode: .common)
            stream.delegate = nil
        }
        private func finish(_ success: Bool) {
            guard let done = completion else { return }
            completion = nil
            close()
            done(success)
        }
        func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
            guard completion != nil else { return }
            if eventCode.contains(.errorOccurred) || eventCode.contains(.endEncountered) || LabClock.now >= deadline {
                finish(false); return
            }
            guard eventCode.contains(.hasSpaceAvailable) else { return }
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let start = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return stream.write(start.advanced(by: offset), maxLength: min(16_384, bytes.count - offset))
            }
            guard written >= 0 else { finish(false); return }
            offset += written
            if offset == bytes.count { finish(true) }
        }
    }
#endif

    func host(code:String, scope:String? = nil, account:String? = nil, remembered:Bool = false) {
        reset(); isHost = true; pairing = code
        self.scope=scope; self.account=account; reconnecting=remembered; secureHandshake=scope != nil
        link.delegate = self
        var info = ["role":"mac","lookup":lookup]
        if let scope { info["remember"]=scope; info["mode"]=remembered ? "resume" : "enroll" }
        advertiser = MCNearbyServiceAdvertiser(peer: identity, discoveryInfo: info, serviceType: service)
        advertiser?.delegate = self
        advertiser?.startAdvertisingPeer()
    }
    func join(code:String, scope:String? = nil, account:String? = nil, remembered:Bool = false) {
        reset(); isHost = false; pairing = code.uppercased()
        self.scope=scope; self.account=account; reconnecting=remembered
        link.delegate = self
        browser = MCNearbyServiceBrowser(peer: identity, serviceType: service)
        browser?.delegate = self
        browser?.startBrowsingForPeers()
    }
    func reset() {
#if POSE_COUNTUP_VERIFICATION
        closeEvidenceTransfer()
#endif
#if os(macOS) && POSE_TRACE_RECEIVER
        do { try discardTraceReceive() }
        catch { onError?("観測ログの一時ファイルを破棄できませんでした。") }
        authenticatedTracePeerID = nil
#endif
#if os(iOS)
        traceSender?.stop()
        traceSender = nil
        traceOffer = nil
        traceGrant = nil
        traceNextIndex = 0
        traceAwaitingIndex = nil
        traceAcknowledged = false
        traceBytesSent = 0
#endif
        tracePreparation = nil
        advertiser?.stopAdvertisingPeer(); advertiser = nil
        browser?.stopBrowsingForPeers(); browser = nil
        peer = nil; authenticatedResourceEpoch = nil; attempt = nil; pairing = ""; nonce = nil
        scope=nil; account=nil; reconnecting=false; secureHandshake=false
        exchange=nil; newKey=nil; sessionDeadline=UUID()
        link.disconnect()
        identity = MCPeerID(displayName:"PoseLab-" + UUID().uuidString)
        link = MCSession(peer: identity, securityIdentity: nil, encryptionPreference: .required)
    }
    @discardableResult
    func send(_ message: LabMessage) -> Bool {
        guard let peer else { return false }
        return send(message, to: peer)
    }
#if POSE_LIVE_ANALYSIS
    var onLivePoseAnalysis: ((LivePoseStream.Packet, Double) -> Void)?
    var onSideReleaseAnalysis: ((SideReleaseDetector.Transition, Double) -> Void)?

    func sendSideReleaseAnalysis(_ transition: SideReleaseDetector.Transition) {
        guard !LabBuildScope.diagnostics, !isHost, let peer,
              let bytes = SideReleaseDetector.Transport.encode(transition) else { return }
        try? link.send(bytes, toPeers: [peer], with: .reliable)
    }

    @discardableResult
    func sendLivePoseAnalysis(_ packet: LivePoseStream.Packet) -> Bool {
        guard !LabBuildScope.diagnostics, !isHost, let peer, let bytes = LivePoseStream.encode(packet) else { return false }
        do {
            switch packet {
            case .setup: try link.send(bytes, toPeers: [peer], with: .reliable)
            case .frame: try link.send(bytes, toPeers: [peer], with: .unreliable)
            }
            return true
        } catch {
            return false
        }
    }

#endif

    func sendLivePose(_ packet:LabMessage) {
        guard !isHost,let peer,let bytes=try? JSONEncoder().encode(packet),bytes.count<=2048 else { return }
        try? link.send(bytes,toPeers:[peer],with:.unreliable)
    }
    private func send(_ message: LabMessage, to: MCPeerID) -> Bool {
        do { try link.send(JSONEncoder().encode(message), toPeers: [to], with: .reliable); return true }
        catch { onError?("送信できませんでした"); return false }
    }
    func sendPreview(_ jpeg: Data) {
        guard !isHost, let peer, !jpeg.isEmpty, jpeg.count <= Self.previewLimit else { return }
        var packet = Self.previewMagic
        packet.append(jpeg)
        try? link.send(packet, toPeers: [peer], with: .unreliable)
    }
#if POSE_COUNTUP_VERIFICATION
    private var evidenceSenders: [EvidenceOutput] = []
    private var evidenceReceivers: [String: EvidenceInput] = [:]
    private var evidenceReceive: (run: UUID, epoch: UUID, folder: URL)?
    private var evidenceReceived: Set<String> = []
    var onEvidenceFailure: ((UUID) -> Void)?
#endif

    /// Set only for the authenticated, armed Count Up take on the Mac.
    var countUpMediaRun: UUID?

    func share(_ url: URL, name: String) {
        guard !LabBuildScope.countUpVerification, let peer else { return }
        link.sendResource(at: url, withName: name, toPeer: peer) { [weak self] error in
            if error != nil { DispatchQueue.main.async { self?.onError?("ファイル転送失敗。元データは撮影端末に保存されています。") } }
        }
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer p: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            guard self.advertiser === advertiser, self.attempt == nil, self.peer == nil else { invitationHandler(false,nil); return }
            if self.secureHandshake {
                // A new transport is still authenticated after the invitation.
                guard let context, context.count <= 1024, let invitation = try? JSONDecoder().decode(LabMessage.self,from:context),
                      let nonce=invitation.id, invitation.kind=="trust-invite",
                      LabTrust.matches(invitation.code,self.trustProof("invite",nonce,p)) else { invitationHandler(false,nil);return }
            }
            self.attempt = p; invitationHandler(true,self.link)
            if self.secureHandshake {
                let tag=self.sessionDeadline
                DispatchQueue.main.asyncAfter(deadline:.now()+12) { [weak self] in
                    guard let self, self.sessionDeadline==tag, self.peer==nil, self.attempt != nil else { return }
                    self.reject()
                }
            }
        }
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async {
            guard self.advertiser === advertiser else { return }
            self.onError?("Macの接続待ちを開始できませんでした。Macのローカルネットワーク許可を確認してください。")
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer p: MCPeerID, withDiscoveryInfo info: [String : String]?) {
        DispatchQueue.main.async {
            guard self.browser === browser, info?["role"] == "mac", info?["lookup"] == self.lookup, self.attempt == nil else { return }
            let advertised = info?["remember"]
            if let advertised, advertised != self.scope { return }
            if self.reconnecting, advertised == nil || info?["mode"] != "resume" { return }
            if !self.reconnecting, info?["mode"] == "resume" { return }
            self.secureHandshake=advertised != nil
            self.attempt = p
            var context: Data?
            if self.secureHandshake {
                let i = UUID()
                context = try? JSONEncoder().encode(LabMessage(kind:"trust-invite",id:i,code:self.trustProof("invite",i,p)))
            }
            self.onDiscovery?()
            browser.invitePeer(p, to: self.link, withContext: context, timeout: 10)
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async {
            guard self.browser === browser else { return }
            self.onError?("Macを検索できません。設定のローカルネットワークの許可を確認してください。")
        }
    }
    func session(_ session: MCSession, peer p: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard session === self.link, self.attempt == p else { return }
            if state == .connected && !self.isHost {
                let nonce = UUID()
                self.nonce = nonce
                if self.secureHandshake {
                    if !self.reconnecting { self.exchange=Curve25519.KeyAgreement.PrivateKey() }
                    let pub=self.exchange?.publicKey.rawRepresentation
                    _ = self.send(.init(kind:"trust-hello",id:nonce,code:self.trustProof("mobile",nonce,p,mobile:pub),
                                        scope:self.scope,publicKey:pub),to:p)
                } else {
                    _ = self.send(.init(kind:"hello",id:nonce,code:self.token("phone",nonce,to:p)),to:p)
                }
            } else if state == .notConnected {
                self.reset(); self.onReady?(false)
            }
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer p: MCPeerID) {
#if POSE_LIVE_ANALYSIS
        if SideReleaseDetector.Transport.recognizes(data) {
            let arrived = LabClock.now
            guard !LabBuildScope.diagnostics, let transition = SideReleaseDetector.Transport.decode(data) else { return }
            DispatchQueue.main.async {
                guard session === self.link, self.isHost, self.peer == p else { return }
                self.onSideReleaseAnalysis?(transition, arrived)
            }
            return
        }
        if LivePoseStream.recognizes(data) {
            let arrived = LabClock.now
            guard !LabBuildScope.diagnostics, let packet = LivePoseStream.decode(data) else { return }
            DispatchQueue.main.async {
                guard session === self.link, self.isHost, self.peer == p else { return }
                self.onLivePoseAnalysis?(packet, arrived)
            }
            return
        }
#endif
        if data.starts(with: Self.previewMagic) {
            guard data.count > Self.previewMagic.count, data.count <= Self.previewLimit + Self.previewMagic.count else { return }
            DispatchQueue.main.async {
                guard session === self.link, self.isHost, p == self.peer else { return }
                self.onPreview?(Data(data.dropFirst(Self.previewMagic.count)))
            }
            return
        }
        guard data.count <= 2048, let m = try? JSONDecoder().decode(LabMessage.self, from: data) else { return }
        DispatchQueue.main.async {
            guard session === self.link, self.attempt == p else { return }
            if self.peer == nil {
                if self.secureHandshake { self.authenticateTrusted(m,from:p);return }
                if self.isHost {
                    guard m.kind == "hello", let nonce = m.id, !self.pairing.isEmpty, m.code == self.token("phone",nonce,to:p) else {
                        self.reset(); self.onError?("接続コードが違います。新しいコードでやり直してください。"); return
                    }
                    guard self.send(.init(kind:"accepted",id:nonce,code:self.token("mac",nonce,to:p)),to:p) else { self.reset(); return }
                    self.advertiser?.stopAdvertisingPeer()
                } else {
                    guard m.kind == "accepted", let nonce = self.nonce, nonce == m.id,
                          m.code == self.token("mac",nonce,to:p) else { self.reset(); self.onError?("Macの接続確認に失敗しました"); return }
                    self.browser?.stopBrowsingForPeers()
                }
                self.peer = p; self.pairing = ""; self.onReady?(true)
                return
            }
            guard self.peer == p else { return }
            if LabMessageRoute.isTraceNegotiation(m.kind) { self.receiveTraceNegotiation(m); return }
            self.onMessage?(m)
        }
    }
    private func authenticateTrusted(_ m:LabMessage, from p:MCPeerID) {
        guard let n=m.id, let scope, m.scope==scope, let account, !pairing.isEmpty else { reject();return }
        if isHost {
            if m.kind=="trust-commit", !reconnecting, nonce==n, let key=newKey,
               LabTrust.matches(m.code,trustProof("commit",n,p,secret:key)) {
                guard LabTrust.save(key,account:account) else { reject();return }
                guard send(.init(kind:"trust-ready",id:n,code:trustProof("ready",n,p,secret:key),scope:scope),to:p) else { reject();return }
                authenticated(p);return
            }
            guard m.kind=="trust-hello", nonce==nil,
                  reconnecting == (m.publicKey == nil),
                  LabTrust.matches(m.code,trustProof("mobile",n,p,mobile:m.publicKey)) else { reject();return }
            nonce=n
            if reconnecting {
                guard send(.init(kind:"trust-accepted",id:n,code:trustProof("mac",n,p),scope:scope),to:p) else { reject();return }
                authenticated(p)
            } else if let mobile=m.publicKey {
                let local=Curve25519.KeyAgreement.PrivateKey()
                let mac=local.publicKey.rawRepresentation
                guard let key=try? LabTrust.derive(local,mobile,code:pairing,scope:scope,nonce:n) else { reject();return }
                newKey=key
                guard send(.init(kind:"trust-accepted",id:n,code:trustProof("mac",n,p,mobile:mobile,mac:mac),
                                 scope:scope,publicKey:mac),to:p) else { reject();return }
            }
        } else {
            if m.kind=="trust-ready", let key=newKey, nonce==n, LabTrust.matches(m.code,trustProof("ready",n,p,secret:key)) {
                guard LabTrust.save(key,account:account) else { reject();return }
                authenticated(p);return
            }
            let mobile=exchange?.publicKey.rawRepresentation
            guard m.kind=="trust-accepted", nonce==n, newKey==nil, reconnecting == (m.publicKey == nil),
                  LabTrust.matches(m.code,trustProof("mac",n,p,mobile:mobile,mac:m.publicKey)) else { reject();return }
            if reconnecting { authenticated(p) }
            else if let exchange, let mac=m.publicKey,
                    let key=try? LabTrust.derive(exchange,mac,code:pairing,scope:scope,nonce:n) {
                newKey=key
                guard send(.init(kind:"trust-commit",id:n,code:trustProof("commit",n,p,secret:key),scope:scope),to:p) else { reject();return }
            } else { reject() }
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName n: String, fromPeer p: MCPeerID) {
#if POSE_COUNTUP_VERIFICATION && os(macOS)
        DispatchQueue.main.async { self.receiveEvidence(stream, name: n, from: p, session: session) }
#elseif os(macOS) && POSE_TRACE_RECEIVER
        handleTraceStream(stream, name: n, from: p, session: session)
#else
        stream.close()
#endif
    }
    func session(_ session: MCSession, didStartReceivingResourceWithName n: String, fromPeer p: MCPeerID, with progress: Progress) {
        if LabBuildScope.countUpVerification || LabResourceRoute.isReservedTrace(n) { progress.cancel(); return }
        DispatchQueue.main.async {
            let countUp = self.countUpMediaRun.map { id in
                ["video.mov", "landmarks.ndjson", "run.json"].contains { n == "\(id.uuidString)-\($0)" }
            } == true
            let limit: Int64 = countUp ? LabRecordingMode.countUpMediaLimit(n) : 512_000_000
            guard session === self.link, self.isHost, self.peer == p, progress.totalUnitCount <= limit else {
                progress.cancel()
                return
            }
        }
    }
    func session(_ session: MCSession, didFinishReceivingResourceWithName n: String, fromPeer p: MCPeerID, at localURL: URL?, withError error: Error?) {
        guard !LabBuildScope.countUpVerification, !LabResourceRoute.isReservedTrace(n), error == nil, let localURL else { return }
        let deliver = {
            guard session === self.link, self.isHost, self.peer == p else { return }
            self.onFile?(n,localURL)
        }
        if Thread.isMainThread { deliver() } else { DispatchQueue.main.sync(execute: deliver) }
    }
}

#if POSE_COUNTUP_VERIFICATION
extension LabPeer {
    func prepareEvidenceReceive(run: UUID, folder: URL) -> Bool {
        guard isHost, let epoch = registeredAuthenticatedEpoch else { return false }
        closeEvidenceTransfer()
        evidenceReceive = (run, epoch, folder)
        return true
    }

    func closeEvidenceTransfer() {
        evidenceReceive = nil
        evidenceReceived.removeAll()
        for transfer in evidenceReceivers.values { transfer.close() }
        evidenceReceivers.removeAll()
        for transfer in evidenceSenders { transfer.close() }
        evidenceSenders.removeAll()
    }

    func shareEvidence(_ folder: URL, run: UUID, includeVideo: Bool, failed: @escaping () -> Void) {
        guard !isHost, let peer, let epoch = registeredAuthenticatedEpoch else { failed(); return }
        var rejected = false
        let artifacts = includeVideo ? ["run.json", "landmarks.ndjson", "video.mov"] : ["run.json", "landmarks.ndjson"]
        for file in artifacts {
            do {
                let url = folder.appendingPathComponent(file)
                let size = try EvidenceRecordingPolicy.requireTransferable(url, name: file)
                let name = EvidenceRecordingPolicy.Offer(run: run, file: file, bytes: size).name
                let input = try FileHandle(forReadingFrom: url)
                let stream = try link.startStream(withName: name, toPeer: peer)
                let output = EvidenceOutput(stream: stream, input: input, bytes: size)
                evidenceSenders.append(output)
                output.open { [weak self, weak output] ok in
                    guard let self, self.registeredAuthenticatedEpoch == epoch, let output else { return }
                    self.evidenceSenders.removeAll { $0 === output }
                    if !ok { failed() }
                }
            } catch { rejected = true }
        }
        if rejected { failed() }
    }

    private func receiveEvidence(_ stream: InputStream, name: String, from sender: MCPeerID, session: MCSession) {
        guard session === link, isHost, peer == sender, let transfer = evidenceReceive,
              registeredAuthenticatedEpoch == transfer.epoch else { stream.close(); return }
        guard let offer = EvidenceRecordingPolicy.Offer(name: name), offer.run == transfer.run,
              !evidenceReceived.contains(offer.file), evidenceReceivers[offer.file] == nil
        else { stream.close(); return }
        do {
            let file = try EvidenceRecordingPolicy.IncomingFile(directory: transfer.folder, offer: offer)
            let receiver = EvidenceInput(stream: stream, file: file)
            evidenceReceivers[offer.file] = receiver
            receiver.open { [weak self] url in
                guard let self, self.evidenceReceive?.run == offer.run,
                      self.registeredAuthenticatedEpoch == transfer.epoch else { return }
                self.evidenceReceivers.removeValue(forKey: offer.file)
                if let url {
                    self.evidenceReceived.insert(offer.file)
                    self.onFile?(offer.run.uuidString + "-" + offer.file, url)
                } else {
                    self.onEvidenceFailure?(offer.run)
                }
            }
        } catch {
            stream.close()
            onEvidenceFailure?(transfer.run)
        }
    }
}

private final class EvidenceInput: NSObject, StreamDelegate {
    let stream: InputStream
    let file: EvidenceRecordingPolicy.IncomingFile
    private var finished: ((URL?) -> Void)?

    init(stream: InputStream, file: EvidenceRecordingPolicy.IncomingFile) {
        self.stream = stream
        self.file = file
    }

    func open(_ finished: @escaping (URL?) -> Void) {
        self.finished = finished
        stream.delegate = self
        stream.schedule(in: .main, forMode: .common)
        stream.open()
    }

    func close() {
        stream.delegate = nil
        stream.remove(from: .main, forMode: .common)
        stream.close()
        file.discard()
        finished = nil
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        guard let finished else { return }
        do {
            switch event {
            case .hasBytesAvailable:
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                let count = self.stream.read(&buffer, maxLength: buffer.count)
                guard count >= 0 else { throw EvidenceRecordingPolicy.StorageFailure.transferLimit }
                if count > 0 { try file.append(Data(buffer.prefix(count))) }
            case .endEncountered:
                try file.finish()
                finished(file.url)
                close()
            case .errorOccurred:
                throw EvidenceRecordingPolicy.StorageFailure.transferLimit
            default: break
            }
        } catch {
            close()
            finished(nil)
        }
    }
}

private final class EvidenceOutput: NSObject, StreamDelegate {
    let stream: OutputStream
    let input: FileHandle
    private var remaining: Int64
    private var buffer = Data()
    private var offset = 0
    private var finished: ((Bool) -> Void)?

    init(stream: OutputStream, input: FileHandle, bytes: Int64) {
        self.stream = stream
        self.input = input
        remaining = bytes
    }

    func open(_ finished: @escaping (Bool) -> Void) {
        self.finished = finished
        stream.delegate = self
        stream.schedule(in: .main, forMode: .common)
        stream.open()
    }

    func close() {
        stream.delegate = nil
        stream.remove(from: .main, forMode: .common)
        stream.close()
        try? input.close()
        finished = nil
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        guard let finished else { return }
        do {
            switch event {
            case .hasSpaceAvailable:
                if remaining == 0 {
                    guard (try input.read(upToCount: 1))?.isEmpty != false
                    else { throw EvidenceRecordingPolicy.StorageFailure.transferLimit }
                    close()
                    finished(true)
                    return
                }
                if offset == buffer.count {
                    buffer = try input.read(upToCount: Int(min(remaining, 64 * 1024))) ?? Data()
                    offset = 0
                    guard !buffer.isEmpty else { throw EvidenceRecordingPolicy.StorageFailure.transferLimit }
                }
                let count = buffer.withUnsafeBytes { bytes in
                    self.stream.write(bytes.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset),
                                      maxLength: buffer.count - offset)
                }
                guard count >= 0 else { throw EvidenceRecordingPolicy.StorageFailure.transferLimit }
                offset += count
                remaining -= Int64(count)
                if remaining == 0 {
                    let extra = try input.read(upToCount: 1)
                    guard extra?.isEmpty != false else { throw EvidenceRecordingPolicy.StorageFailure.transferLimit }
                    close()
                    finished(true)
                }
            case .errorOccurred, .endEncountered:
                throw EvidenceRecordingPolicy.StorageFailure.transferLimit
            default: break
            }
        } catch {
            close()
            finished(false)
        }
    }
}
#endif
