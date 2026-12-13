import Foundation

/// A local observation archive. Capture adapters must keep original units and
/// report omissions; this store does not infer timestamps or validate live quality.
struct ObservationArchive {
    enum Failure: Error, Equatable { case conflict, invalidInput, unsupportedVersion }
    enum View: String, Codable, Hashable { case front, side, board }
    struct Stream: Codable, Equatable {
        let id: UUID
        let connectionEpoch: UUID
        let view: View
        let width: Int
        let height: Int
        let orientation: String
        let mirrored: Bool
        let cameraRevision: String
        let calibrationRevision: String?
        let estimatorRevision: String?
    }
    struct Clock: Codable, Equatable {
        let id: UUID
        let connectionEpoch: UUID
        let sourceReferenceSeconds: Double
        let macReferenceSeconds: Double
        let macSecondsPerSourceSecond: Double
        let uncertaintySeconds: Double
    }
    struct Joint: Codable, Equatable {
        let index: Int
        let x: Double
        let y: Double
        let z: Double?
        let visibility: Double?
        let presence: Double?
    }
    enum FrameStatus: String, Codable { case observed, notCaptured, estimatorFailed }
    enum SourceDisposition: String, Codable {
        case pose, noBody, deliberateSkip, busySkip, estimatorError, physicalDrop
    }

    struct Frame: Codable, Equatable {
        let sequence: Int64
        let captureSourceSeconds: Double?
        let sourcePTS: Int64?
        let sourceTimeScale: Int32?
        let clockID: UUID?
        let status: FrameStatus
        let joints: [Joint]
        // Older schema-1 batches lack this field. Preserve their coarse status.
        var sourceDisposition: SourceDisposition? = nil
    }
    enum CandidateKind: String, Codable { case boardCenter, boardTip, release, impact, scoreRead, roundBoundary }
    struct Candidate: Codable, Equatable {
        let id: UUID
        let kind: CandidateKind
        let frameSequence: Int64
        let imageX: Double?
        let imageY: Double?
        let confidence: Double?
        let label: String?
        let earliestSourceSeconds: Double?
        let latestSourceSeconds: Double?
    }
    struct Batch: Codable, Equatable {
        let schemaVersion: Int
        let gameID: UUID
        let id: UUID
        let stream: Stream
        let clocks: [Clock]
        let frames: [Frame]
        let candidates: [Candidate]
    }
    struct FeatureRun: Codable, Equatable {
        let schemaVersion: Int
        let gameID: UUID
        let throwID: UUID
        let revisionID: UUID
        let algorithmRevision: String
        let windowStartMs: Int
        let windowEndMs: Int
        let batchIDs: [UUID]
        let candidateIDs: [UUID]
        let values: [String: Double]
    }

    let root: URL

    func save(_ batch: Batch) throws {
        try check(batch)
        try store(batch, at: batchURL(gameID: batch.gameID, id: batch.id))
    }

    func batch(gameID: UUID, id: UUID) throws -> Batch {
        let value = try load(Batch.self, from: batchURL(gameID: gameID, id: id))
        guard value.gameID == gameID, value.id == id else { throw Failure.invalidInput }
        try check(value)
        return value
    }

    func save(_ run: FeatureRun) throws {
        try check(run, gameID: run.gameID, throwID: run.throwID, revisionID: run.revisionID)
        try store(run, at: runURL(gameID: run.gameID, throwID: run.throwID, revisionID: run.revisionID))
    }

    func run(gameID: UUID, throwID: UUID, revisionID: UUID) throws -> FeatureRun {
        let value = try load(FeatureRun.self, from: runURL(gameID: gameID, throwID: throwID, revisionID: revisionID))
        try check(value, gameID: gameID, throwID: throwID, revisionID: revisionID)
        return value
    }

    private func game(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    private func batchURL(gameID: UUID, id: UUID) -> URL {
        game(gameID).appendingPathComponent("observations", isDirectory: true).appendingPathComponent(id.uuidString + ".json")
    }

    private func runURL(gameID: UUID, throwID: UUID, revisionID: UUID) -> URL {
        game(gameID).appendingPathComponent("derived", isDirectory: true)
            .appendingPathComponent(throwID.uuidString, isDirectory: true)
            .appendingPathComponent(revisionID.uuidString + ".json")
    }

    private func check(_ b: Batch) throws {
        guard b.schemaVersion == 1 else { throw Failure.unsupportedVersion }
        let clockIDs = Set(b.clocks.map(\.id))
        let frames = Set(b.frames.map(\.sequence))
        guard b.stream.width > 0, b.stream.height > 0, !b.frames.isEmpty,
              clockIDs.count == b.clocks.count, frames.count == b.frames.count,
              b.clocks.allSatisfy({
                  $0.connectionEpoch == b.stream.connectionEpoch &&
                  $0.sourceReferenceSeconds.isFinite && $0.macReferenceSeconds.isFinite &&
                  $0.macSecondsPerSourceSecond.isFinite && $0.macSecondsPerSourceSecond > 0 &&
                  $0.uncertaintySeconds.isFinite && $0.uncertaintySeconds >= 0
              }), b.frames.allSatisfy({ f in
                  guard f.sequence >= 0, (f.sourcePTS == nil) == (f.sourceTimeScale == nil),
                        f.sourceTimeScale.map({ $0 > 0 }) ?? true,
                        f.captureSourceSeconds.map(\.isFinite) ?? true,
                        f.clockID.map({ clockIDs.contains($0) && f.captureSourceSeconds != nil }) ?? true,
                        Set(f.joints.map(\.index)).count == f.joints.count else { return false }
                  switch f.sourceDisposition {
                  case .pose: return f.status == .observed && !f.joints.isEmpty && f.sourcePTS != nil
                  case .noBody, .deliberateSkip, .busySkip:
                      return f.status == .observed && f.joints.isEmpty && f.sourcePTS != nil
                  case .estimatorError: return f.status == .estimatorFailed && f.joints.isEmpty && f.sourcePTS != nil
                  case .physicalDrop: return f.status == .notCaptured && f.joints.isEmpty
                  case nil: return f.status == .observed || f.joints.isEmpty
                  }
              }), Set(b.candidates.map(\.id)).count == b.candidates.count,
              b.candidates.allSatisfy({ c in
                  guard frames.contains(c.frameSequence),
                        (c.earliestSourceSeconds == nil) == (c.latestSourceSeconds == nil) else { return false }
                  if let lo = c.earliestSourceSeconds, let hi = c.latestSourceSeconds { return lo <= hi }
                  return true
              }) else { throw Failure.invalidInput }
    }

    private func check(_ run: FeatureRun, gameID: UUID, throwID: UUID, revisionID: UUID) throws {
        guard run.schemaVersion == 1 else { throw Failure.unsupportedVersion }
        guard run.gameID == gameID, run.throwID == throwID, run.revisionID == revisionID,
              !run.batchIDs.isEmpty, Set(run.batchIDs).count == run.batchIDs.count,
              !run.algorithmRevision.isEmpty, run.windowStartMs < run.windowEndMs,
              Set(run.candidateIDs).count == run.candidateIDs.count else { throw Failure.invalidInput }
        let candidates = try run.batchIDs.flatMap { id in
            try batch(gameID: gameID, id: id).candidates.map(\.id)
        }
        guard Set(candidates).count == candidates.count,
              Set(run.candidateIDs).isSubset(of: Set(candidates)) else { throw Failure.invalidInput }
    }

    private struct Version: Decodable { let schemaVersion: Int }

    func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        guard try decoder.decode(Version.self, from: data).schemaVersion == 1 else {
            throw Failure.unsupportedVersion
        }
        return try decoder.decode(type, from: data)
    }

    @discardableResult
    func store<T: Encodable>(_ value: T, at destination: URL, allowExisting: Bool = true,
                             checkSize: ((Int64) throws -> Void)? = nil) throws -> Bool {
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(value)
        try checkSize?(Int64(bytes.count))
        let temporary = folder.appendingPathComponent("." + UUID().uuidString + ".tmp")
        defer { try? fm.removeItem(at: temporary) }
        try bytes.write(to: temporary, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        // Publish using an exclusive hard link: the final file is complete, and
        // publishing the same identifier concurrently cannot replace earlier bytes.
        do {
            try fm.linkItem(at: temporary, to: destination)
            return true
        } catch {
            guard let existing = try? Data(contentsOf: destination) else { throw error }
            if allowExisting && existing != bytes { throw Failure.conflict }
            return false
        }
    }
}
