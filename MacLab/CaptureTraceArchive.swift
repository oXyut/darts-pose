import Foundation

/// Replay of the capture-side tap. Commits describe which events were stored,
/// never whether an unobserved frame or inference can be reconstructed.
struct CaptureTraceArchive {
    enum Failure: Error, Equatable { case invalidInput, outOfOrder, invalidBoundary, conflict, unsupportedVersion }

    struct Chunk: Codable, Equatable {
        let schemaVersion: Int
        let takeID: UUID
        let index: Int
        let records: [CaptureObservationTap.Event]
    }

    struct Commit: Codable, Equatable {
        let schemaVersion: Int
        let takeID: UUID
        let chunkCount: Int
        let frameCount: Int64
        let indeterminateSpanCount: Int
        let indeterminateFrameCount: Int
        let endReason: CaptureObservationTap.EndReason
        let observationsIncomplete: Bool
    }

    let root: URL
    private let fm = FileManager.default

    /// One serialized owner for a take's destination. A crash can leave
    /// uncommitted chunks, which may be read as partial evidence but do not pass replay.
    func append(_ chunk: Chunk) throws {
        try check(chunk, takeID: chunk.takeID, index: chunk.index)
        let take = folder(chunk.takeID)
        let file = take.appendingPathComponent("\(chunk.index).json")
        if fm.fileExists(atPath: commitURL(chunk.takeID).path) {
            let commit = try decode(Commit.self, at: commitURL(chunk.takeID))
            guard commit.takeID == chunk.takeID, commit.schemaVersion == 1, chunk.index < commit.chunkCount,
                  try decode(Chunk.self, at: file) == chunk else { throw Failure.conflict }
            return
        }
        try publish(chunk, to: file)
    }

    func chunk(takeID: UUID, index: Int) throws -> Chunk {
        guard (0..<4_096).contains(index) else { throw Failure.invalidInput }
        let chunk = try decode(Chunk.self, at: folder(takeID).appendingPathComponent("\(index).json"))
        try check(chunk, takeID: takeID, index: index)
        return chunk
    }

    /// Commits a terminal record only after verifying contiguous chunks and
    /// the event stream. A missing chunk or missing end is a failed seal.
    func seal(takeID: UUID, chunkCount: Int) throws -> Commit {
        let summary = try inspect(takeID: takeID, chunkCount: chunkCount)
        try publish(summary, to: commitURL(takeID))
        return summary
    }

    /// A successfully verified trace may still contain indeterminate capture.
    func verify(takeID: UUID) throws -> Commit {
        let commit = try decode(Commit.self, at: commitURL(takeID))
        guard commit.schemaVersion == 1 else { throw Failure.unsupportedVersion }
        guard commit.takeID == takeID else { throw Failure.invalidInput }
        let rebuilt = try inspect(takeID: takeID, chunkCount: commit.chunkCount)
        guard rebuilt == commit else { throw Failure.conflict }
        return rebuilt
    }

    private func inspect(takeID: UUID, chunkCount: Int) throws -> Commit {
        guard (1...4_096).contains(chunkCount) else { throw Failure.invalidInput }
        let names = try fm.contentsOfDirectory(at: folder(takeID), includingPropertiesForKeys: nil,
                                              options: [.skipsHiddenFiles]).map(\.lastPathComponent)
        guard Set(names.filter { $0 != "commit.json" }) == Set((0..<chunkCount).map { "\($0).json" })
        else { throw Failure.outOfOrder }

        var started = false, frames: Int64 = 0, spans = 0, indeterminate = 0
        var highestAnchor: Int64?
        var terminal: (CaptureObservationTap.EndReason, Bool)?
        for index in 0..<chunkCount {
            for event in try chunk(takeID: takeID, index: index).records {
                guard terminal == nil else { throw Failure.invalidBoundary }
                switch event {
                case .began(let id, _, let orientation):
                    guard id == takeID, !started, !orientation.isEmpty, orientation.utf8.count <= 256 else {
                        throw Failure.invalidBoundary
                    }
                    started = true
                case .frame(let id, let seq, let stamp, let disposition):
                    guard started, id == takeID, seq == frames, stampIsValid(stamp) else { throw Failure.outOfOrder }
                    switch disposition {
                    case .indeterminate: indeterminate += 1
                    case .physicalDrop: break
                    default:
                        guard stamp.native != nil else { throw Failure.invalidBoundary }
                    }
                    frames += 1
                case .indeterminateSpan(let id, let after, let stamp, _):
                    guard started, id == takeID, (after ?? 0) >= 0, stampIsValid(stamp) else {
                        throw Failure.invalidBoundary
                    }
                    if let after { highestAnchor = max(highestAnchor ?? after, after) }
                    spans += 1
                case .ended(let id, let reason, let incomplete):
                    let evidenceIsIncomplete = spans > 0 || indeterminate > 0 || frames == 0
                    guard started, id == takeID, highestAnchor.map({ $0 < frames }) ?? true,
                          incomplete || !evidenceIsIncomplete else { throw Failure.invalidBoundary }
                    terminal = (reason, incomplete)
                }
            }
        }
        guard let terminal else { throw Failure.invalidBoundary }
        return .init(schemaVersion: 1, takeID: takeID, chunkCount: chunkCount, frameCount: frames,
                     indeterminateSpanCount: spans, indeterminateFrameCount: indeterminate,
                     endReason: terminal.0, observationsIncomplete: terminal.1)
    }

    private func check(_ chunk: Chunk, takeID: UUID, index: Int) throws {
        guard chunk.schemaVersion == 1 else { throw Failure.unsupportedVersion }
        guard chunk.takeID == takeID, chunk.index == index, (0..<4_096).contains(index),
              (1...120).contains(chunk.records.count) else { throw Failure.invalidInput }
        for r in chunk.records {
            switch r {
            case .began(_, _, let orientation):
                guard !orientation.isEmpty, orientation.utf8.count <= 256 else { throw Failure.invalidInput }
            case .frame(_, _, _, .pose(let points)):
                guard (1...64).contains(points.count) else { throw Failure.invalidInput }
            default: break
            }
        }
    }

    private func stampIsValid(_ stamp: CaptureObservationTap.Stamp) -> Bool {
        (stamp.native.map { $0.scale > 0 } ?? true) && (stamp.sourceHostSeconds?.isFinite ?? true)
    }

    private func folder(_ id: UUID) -> URL {
        root.appendingPathComponent("capture-trace", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func commitURL(_ id: UUID) -> URL { folder(id).appendingPathComponent("commit.json") }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func publish<T: Encodable>(_ value: T, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        let staged = dir.appendingPathComponent("." + UUID().uuidString + ".tmp")
        defer { try? fm.removeItem(at: staged) }
        try data.write(to: staged, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        do { try fm.linkItem(at: staged, to: url) }
        catch {
            guard let existing = try? Data(contentsOf: url) else { throw error }
            guard data == existing else { throw Failure.conflict }
        }
    }
}
