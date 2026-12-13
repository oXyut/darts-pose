import Foundation

enum LabSlot: String, CaseIterable {
    case phone = "iphone", tablet = "ipad"
    var title: String { self == .phone ? "iPhone" : "iPad" }
    var files: Set<String> { Set(Self.media.map { rawValue + "-" + $0 }) }
    static let media: Set<String> = ["video.mov", "landmarks.ndjson", "run.json"]
    func destination(for name: String, run: UUID) -> String? {
        let prefix = run.uuidString + "-"
        guard name.hasPrefix(prefix) else { return nil }
        let suffix = String(name.dropFirst(prefix.count))
        return Self.media.contains(suffix) ? rawValue + "-" + suffix : nil
    }
}

struct ThreeRun {
    let id: UUID
    let due: Double
    private(set) var armed = Set<LabSlot>()
    private(set) var files = Set<String>()
    private(set) var committed = false
    private(set) var confirmed = Set<LabSlot>()
    var macSaved = false
    var macPrepared = false

    mutating func arm(_ slot: LabSlot, id: UUID) {
        guard id == self.id, !committed else { return }
        armed.insert(slot)
    }

    mutating func commit(now: Double, connected: Set<LabSlot>) -> Bool {
        let all = Set(LabSlot.allCases)
        guard macPrepared, !committed, armed == all, connected == all,
              now.isFinite, due - now >= 0.35 else { return false }
        committed = true
        return true
    }

    mutating func confirm(_ slot: LabSlot, id: UUID) {
        guard committed, id == self.id else { return }
        confirmed.insert(slot)
    }

    var fullyConfirmed: Bool { confirmed == Set(LabSlot.allCases) }

    func destination(for name: String, from slot: LabSlot) -> String? {
        guard committed, let file = slot.destination(for: name, run: id),
              !files.contains(file) else { return nil }
        return file
    }

    mutating func saved(_ file: String, from slot: LabSlot) {
        guard committed, slot.files.contains(file) else { return }
        files.insert(file)
    }

    var complete: Bool {
        fullyConfirmed && macSaved && LabSlot.allCases.allSatisfy { $0.files.isSubset(of: files) }
    }
}

/// Recording purpose is explicit; a log probe must not imply calibrated measurements.
enum ThreeCapturePurpose: String {
    case measurement
    case observationDiagnostics
    case countUp
    case countUpEvidence

    var automaticStopSeconds: Double? { self == .observationDiagnostics ? 4 : nil }

    func recordingRoot(documents: URL, applicationSupport: URL) -> URL {
        switch self {
        case .measurement: return documents.appendingPathComponent("PoseTrack-Lab-3", isDirectory: true)
        case .countUp: return applicationSupport.appendingPathComponent("CountUpRecordings", isDirectory: true)
        case .countUpEvidence: return applicationSupport.appendingPathComponent("CountUpEvidence", isDirectory: true)
        case .observationDiagnostics: return applicationSupport.appendingPathComponent("ProbeRecordings", isDirectory: true)
        }
    }

    func mayStart(commonReady: Bool, boardReady: Bool,
                  diagnosticsBuild: Bool, macObservationOptIn: Bool, sourcesReady: Bool = false, countUpReady: Bool = false) -> Bool {
        guard commonReady, (!macObservationOptIn || sourcesReady) else { return false }
        switch self {
        case .measurement: return boardReady
        case .countUp: return !diagnosticsBuild && boardReady && countUpReady && !macObservationOptIn
        case .countUpEvidence: return !diagnosticsBuild && countUpReady && !macObservationOptIn
        case .observationDiagnostics: return diagnosticsBuild && macObservationOptIn && sourcesReady
        }
    }
}

/// Private output for a diagnostic probe; never consult the normal recording archive.
enum DiagnosticsProbeStorage {
    static func prepare(root: URL) throws {
        guard root.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let fm = FileManager.default
        var root = root
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try fm.attributesOfItem(atPath: root.path)
        guard values.isDirectory == true, values.isSymbolicLink != true,
              let mode = attributes[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0 else { throw CocoaError(.fileWriteNoPermission) }
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        try root.setResourceValues(excluded)
        guard try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        else { throw CocoaError(.fileWriteUnknown) }
    }
}
