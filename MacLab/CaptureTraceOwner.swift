import Foundation

/// Owns local-only diagnostic traces outside removable video staging.
/// Use from a serialized background producer, not from a capture callback.
/// Opening this owner does not enable an observer or start capture.
final class CaptureTraceOwner {
    enum Failure: Error, Equatable { case notOptedIn, invalidRoot, retentionLimit, missingSession, wrongSession, inactive }

    enum End: String, Codable, Equatable {
        case open, finished, failed, cancelled
    }

    enum Persistence: String, Codable, Equatable {
        case open, sealed, unsealed
    }

    enum SealProblem: String, Codable, Equatable {
        case chunkCountUnavailable, missingOrUnexpectedChunks, incompleteOrInvalidTerminal, conflictingEvidence, filesystemOrDecodeError
        case queueSaturated, chunkWriteFailed, sourceEndMissing
    }

    struct Policy {
        var maxTakes = 8
        var maxTakeBytes: UInt64 = 64 * 1_024 * 1_024
        var maxTotalBytes: UInt64 = 256 * 1_024 * 1_024
    }

    struct Lease: Codable, Hashable {
        let takeID: UUID
        fileprivate let localID: UUID
    }

    struct CollectionAssociation: Codable, Equatable {
        let session: UUID
        let slot: String
        let view: String
        let receiverEpoch: UUID
    }

    struct ReservationScope: Codable, Equatable {
        let session: UUID
        let take: UUID
        let epoch: UUID
        var attempt = UUID()
    }

    struct State: Codable, Equatable {
        let lease: Lease
        let end: End
        let persistence: Persistence
        /// nil means no complete trace inspection, not complete observations.
        let observationsIncomplete: Bool?
        let sealProblem: SealProblem?
        let startedAt: Date?
        var collection: CollectionAssociation? = nil
        var reservation: ReservationScope? = nil
        var reservedBytes: UInt64? = nil
    }

    private let root: URL
    private let policy: Policy
    private let fm = FileManager.default
    // Serialize reopened owner instances inside the same application process.
    private static let ioLock = NSLock()
    private static var liveReservations = Set<Lease>()
    // The bounded state and terminal commit must fit within the same take budget.
    private static let terminalAllowance: UInt64 = 4096

    init(applicationSupport: URL, optedIn: Bool, policy: Policy = .init(), createIfMissing: Bool = true) throws {
        guard optedIn else { throw Failure.notOptedIn }
        guard applicationSupport.isFileURL, policy.maxTakes > 0,
              policy.maxTakeBytes > 0, policy.maxTotalBytes > 0 else { throw Failure.invalidRoot }
        self.root = applicationSupport.appendingPathComponent("PoseTrackCaptureDiagnostics", isDirectory: true)
        self.policy = policy
        try locked {
            if fm.fileExists(atPath: root.path) { try checkDirectory(root) }
            else {
                guard createIfMissing else { throw Failure.missingSession }
                try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            var directory = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            guard try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
            else { throw Failure.invalidRoot }
            try retryPendingDiscards()
            try recoverAbandonedEmptyReservations()
        }
    }

    /// A new unique lease is issued for explicitly enabled takes only.
    /// Existing evidence is not silently evicted to make space.
    func begin(takeID: UUID) throws -> Lease {
        try locked { try create(takeID: takeID, reservation: nil) }
    }

    /// Reserve one retained take and its entire application quota before
    /// promising readiness. Creation, accounting and later append share ioLock.
    func reserve(_ scope: ReservationScope) throws -> Lease {
        try locked { try create(takeID: scope.take, reservation: scope) }
    }

    private func create(takeID: UUID, reservation: ReservationScope?) throws -> Lease {
        let listed = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        guard listed.count < policy.maxTakes else { throw Failure.retentionLimit }
        let lease = Lease(takeID: takeID, localID: UUID())
        let budget = reservation.map { _ in policy.maxTakeBytes }
        let state = State(lease: lease, end: .open, persistence: .open, observationsIncomplete: nil,
                          sealProblem: nil, startedAt: Date(), reservation: reservation, reservedBytes: budget)
        if let budget {
            guard budget > Self.terminalAllowance, budget <= policy.maxTotalBytes,
                  try accountedBytes() <= policy.maxTotalBytes - budget else { throw Failure.retentionLimit }
        }
        let dir = folder(lease)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try save(state)
            // An ordinary take must not consume another take's reserved bytes.
            if budget == nil, try accountedBytes(checkOnlyWhenReserved: true) > policy.maxTotalBytes {
                throw Failure.retentionLimit
            }
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
        if reservation != nil { Self.liveReservations.insert(lease) }
        return lease
    }

    func requireReservation(_ lease: Lease, scope: ReservationScope) throws {
        try locked {
            let current = try read(lease)
            guard current.end == .open, current.reservation == scope, current.reservedBytes != nil,
                  Self.liveReservations.contains(lease) else {
                throw Failure.wrongSession
            }
        }
    }

    /// Only an exact, still-empty reservation can be rolled back. Committed,
    /// partial and unrelated traces remain under the normal discard policy.
    func releaseEmpty(_ lease: Lease, scope: ReservationScope) throws {
        try locked {
            guard fm.fileExists(atPath: folder(lease).path) else { return }
            let current = try read(lease)
            guard current.end == .open, current.reservation == scope, current.reservedBytes != nil,
                  try fm.contentsOfDirectory(atPath: folder(lease).path) == ["state.json"] else {
                throw Failure.wrongSession
            }
            try fm.removeItem(at: folder(lease))
            Self.liveReservations.remove(lease)
        }
    }

    func append(_ chunk: CaptureTraceArchive.Chunk, under lease: Lease) throws {
        try locked {
            let status = try read(lease)
            guard status.end == .open, status.reservation == nil || Self.liveReservations.contains(lease) else {
                throw Failure.inactive
            }
            guard chunk.takeID == lease.takeID else { throw Failure.wrongSession }
            let destination = archive(lease)
            // Valid duplicate delivery consumes no capacity and never rewrites.
            if let earlier = try? destination.chunk(takeID: lease.takeID, index: chunk.index) {
                guard earlier == chunk else { throw CaptureTraceArchive.Failure.conflict }
                return
            }
            let n = UInt64(try JSONEncoder().encode(chunk).count)
            let local = try encodedSize(in: folder(lease))
            let budget = status.reservedBytes ?? policy.maxTakeBytes
            // Leave room for the terminal commit and final state within a reserved budget.
            let available = budget - (status.reservedBytes == nil ? 0 : Self.terminalAllowance)
            guard n <= available, local <= available - n else { throw Failure.retentionLimit }
            if status.reservedBytes == nil {
                guard n <= policy.maxTotalBytes,
                      try accountedBytes() <= policy.maxTotalBytes - n else { throw Failure.retentionLimit }
            }
            try destination.append(chunk)
        }
    }

    /// A failed or cancelled recording retains locally observed evidence.
    /// Missing or invalid trace termination is returned as unsealed, not success.
    @discardableResult
    func end(_ outcome: End, under lease: Lease, expectedChunks: Int?, knownLoss: SealProblem? = nil,
             collection: CollectionAssociation? = nil) throws -> State {
        try locked {
            let prior = try read(lease)
            guard outcome != .open else { throw Failure.inactive }
            if prior.end != .open {
                guard prior.end == outcome else { throw Failure.inactive }
                return prior
            }
            var seal: CaptureTraceArchive.Commit?
            var problem: SealProblem?
            if let knownLoss {
                problem = knownLoss
            } else if let expectedChunks {
                do { seal = try archive(lease).seal(takeID: lease.takeID, chunkCount: expectedChunks) }
                catch CaptureTraceArchive.Failure.outOfOrder { problem = .missingOrUnexpectedChunks }
                catch CaptureTraceArchive.Failure.invalidBoundary { problem = .incompleteOrInvalidTerminal }
                catch CaptureTraceArchive.Failure.conflict { problem = .conflictingEvidence }
                catch { problem = .filesystemOrDecodeError }
            } else {
                problem = .chunkCountUnavailable
            }
            var result = State(lease: lease, end: outcome, persistence: seal == nil ? .unsealed : .sealed,
                               observationsIncomplete: seal?.observationsIncomplete, sealProblem: problem, startedAt: prior.startedAt)
            result.collection = seal != nil ? collection : nil
            // On a real filesystem error, throw rather than saying this status was retained.
            try save(result)
            Self.liveReservations.remove(lease)
            return result
        }
    }

    func state(_ lease: Lease) throws -> State {
        try locked {
            let result = try read(lease)
            if result.persistence == .sealed {
                let seal = try archive(lease).verify(takeID: lease.takeID)
                guard seal.observationsIncomplete == result.observationsIncomplete else {
                    throw CaptureTraceArchive.Failure.conflict
                }
            }
            return result
        }
    }

    /// Reopen retained take metadata without returning any filesystem paths.
    func retained() throws -> [State] {
        try locked {
            let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles])
            return try folders.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { dir in
                try checkDirectory(dir)
                guard let id = UUID(uuidString: dir.lastPathComponent) else { throw Failure.invalidRoot }
                let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: dir.appendingPathComponent("state.json")))
                guard state.lease.localID == id else { throw Failure.wrongSession }
                if state.reservation != nil, Self.liveReservations.contains(state.lease),
                   try fm.contentsOfDirectory(atPath: dir.path) == ["state.json"] { return nil }
                return state
            }
        }
    }

    func chunk(_ lease: Lease, index: Int) throws -> CaptureTraceArchive.Chunk {
        try locked {
            _ = try read(lease)
            return try archive(lease).chunk(takeID: lease.takeID, index: index)
        }
    }

    func verifiedCommit(_ lease: Lease) throws -> CaptureTraceArchive.Commit {
        try locked {
            let current = try read(lease)
            guard current.persistence == .sealed else { throw Failure.inactive }
            return try archive(lease).verify(takeID: lease.takeID)
        }
    }

    /// Privacy discard is distinct from a cancelled recording. Rename first so
    /// delayed callbacks and replay cannot see it. A deletion failure is thrown;
    /// the owner can retry it without exposing the quarantined material.
    func discard(_ lease: Lease) throws {
        try locked {
            let old = folder(lease)
            let quarantined = root.appendingPathComponent(".discard-" + lease.localID.uuidString, isDirectory: true)
            if fm.fileExists(atPath: old.path) {
                // A valid neighboring record must never be selected with a forged/stale take ID.
                try checkDirectory(old)
                if let data = try? Data(contentsOf: old.appendingPathComponent("state.json")),
                   let state = try? JSONDecoder().decode(State.self, from: data), state.lease != lease {
                    throw Failure.wrongSession
                }
                // Known lease paths may still be discarded if their metadata is corrupt.
                try fm.moveItem(at: old, to: quarantined)
            }
            if fm.fileExists(atPath: quarantined.path) {
                try checkDirectory(quarantined)
                try fm.removeItem(at: quarantined)
            }
            Self.liveReservations.remove(lease)
        }
    }

    private func recoverAbandonedEmptyReservations() throws {
        for folder in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard UUID(uuidString: folder.lastPathComponent) != nil else { continue }
            try checkDirectory(folder)
            guard (try? fm.contentsOfDirectory(atPath: folder.path)) == ["state.json"] else { continue }
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("state.json")),
                  let state = try? JSONDecoder().decode(State.self, from: data),
                  state.lease.localID.uuidString == folder.lastPathComponent,
                  state.end == .open, state.reservation != nil, state.reservedBytes != nil,
                  !Self.liveReservations.contains(state.lease) else { continue }
            try fm.removeItem(at: folder)
        }
    }

    private func retryPendingDiscards() throws {
        let prefix = ".discard-"
        let items = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for url in items where url.lastPathComponent.hasPrefix(prefix) {
            guard UUID(uuidString: String(url.lastPathComponent.dropFirst(prefix.count))) != nil
            else { throw Failure.invalidRoot }
            try checkDirectory(url)
            try fm.removeItem(at: url)
        }
    }

    private func folder(_ lease: Lease) -> URL {
        root.appendingPathComponent(lease.localID.uuidString, isDirectory: true)
    }

    private func archive(_ lease: Lease) -> CaptureTraceArchive { .init(root: folder(lease)) }

    private func save(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: folder(state.lease).appendingPathComponent("state.json"), options: .atomic)
    }

    private func read(_ lease: Lease) throws -> State {
        let dir = folder(lease)
        guard fm.fileExists(atPath: dir.path) else { throw Failure.missingSession }
        try checkDirectory(dir)
        let result = try JSONDecoder().decode(State.self, from: Data(contentsOf: dir.appendingPathComponent("state.json")))
        guard result.lease == lease else { throw Failure.wrongSession }
        return result
    }

    private func checkDirectory(_ url: URL) throws {
        let detail = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard detail.isDirectory == true, detail.isSymbolicLink != true else { throw Failure.invalidRoot }
    }

    private func accountedBytes(checkOnlyWhenReserved: Bool = false) throws -> UInt64 {
        let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var counted = [(URL, UInt64)]()
        for url in entries {
            try checkDirectory(url)
            // Quarantined data still occupies space but does not reserve growth.
            let bytes: UInt64
            if UUID(uuidString: url.lastPathComponent) != nil {
                let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url.appendingPathComponent("state.json")))
                guard state.lease.localID.uuidString == url.lastPathComponent else { throw Failure.wrongSession }
                bytes = Self.liveReservations.contains(state.lease) ? (state.reservedBytes ?? 0) : 0
            } else { bytes = 0 }
            counted.append((url, bytes))
        }
        if checkOnlyWhenReserved && counted.allSatisfy({ $0.1 == 0 }) { return 0 }
        var total: UInt64 = 0
        for (url, budget) in counted {
            let (next, overflow) = total.addingReportingOverflow(max(budget, try encodedSize(in: url)))
            guard !overflow else { throw Failure.retentionLimit }
            total = next
        }
        return total
    }

    private func encodedSize(in directory: URL) throws -> UInt64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let walker = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        var size: UInt64 = 0
        for url in walker {
            let values = try url.resourceValues(forKeys: Set(keys + [.isDirectoryKey]))
            guard values.isSymbolicLink != true else { throw Failure.invalidRoot }
            let item = try values.isDirectory == true ? encodedSize(in: url) : UInt64(max(0, values.fileSize ?? 0))
            let (total, overflow) = size.addingReportingOverflow(item)
            guard !overflow else { throw Failure.retentionLimit }
            size = total
        }
        return size
    }

    private func locked<T>(_ operation: () throws -> T) rethrows -> T {
        Self.ioLock.lock()
        defer { Self.ioLock.unlock() }
        return try operation()
    }
}

/// Main-queue authorization for asynchronous reads of one sealed trace.
struct CaptureTraceTransfer {
    enum Phase: Equatable { case readingCommit, ready(Int), reading(Int), writing(Int) }
    struct Job: Equatable {
        let id = UUID()
        let lease: CaptureTraceOwner.Lease
        let epoch: UUID
    }

    private(set) var job: Job?
    private var phase: Phase?

    mutating func begin(lease: CaptureTraceOwner.Lease, epoch: UUID) -> Job? {
        guard job == nil else { return nil }
        let next = Job(lease: lease, epoch: epoch)
        job = next
        phase = .readingCommit
        return next
    }

    func allows(_ candidate: Job, epoch: UUID, phase expected: Phase) -> Bool {
        job == candidate && candidate.epoch == epoch && phase == expected
    }

    @discardableResult
    mutating func advance(_ candidate: Job, epoch: UUID, from: Phase, to: Phase) -> Bool {
        guard allows(candidate, epoch: epoch, phase: from) else { return false }
        phase = to
        return true
    }

    @discardableResult
    mutating func cancel(lease: CaptureTraceOwner.Lease) -> Bool {
        guard job?.lease == lease else { return false }
        clear()
        return true
    }

    mutating func clear() {
        job = nil
        phase = nil
    }
}
