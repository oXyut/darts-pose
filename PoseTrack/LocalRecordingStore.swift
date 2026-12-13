import Foundation

/// Deletes one app-listed recording, preserving observation archives and other runs.
/// The caller supplies its own build-scoped root, never a device/container root.
enum LocalRecordingStore {
    enum Failure: Error { case invalidTarget }
    static func discard(_ run: URL, under root: URL) throws {
        let fm = FileManager.default
        let root = root.standardizedFileURL, run = run.standardizedFileURL
        let name = run.lastPathComponent
        guard root.isFileURL, run.isFileURL, run.deletingLastPathComponent() == root,
              !name.hasPrefix("."), name.count > 37,
              name.dropLast(36).last == "_", UUID(uuidString: String(name.suffix(36))) != nil
        else { throw Failure.invalidTarget }
        func privateDirectory(_ url: URL) throws {
            let v = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard v.isDirectory == true, v.isSymbolicLink != true else { throw Failure.invalidTarget }
        }
        try privateDirectory(root)
        let quarantine = root.appendingPathComponent(".discard-" + name, isDirectory: true)
        if fm.fileExists(atPath: run.path) {
            try privateDirectory(run)
            let names = Set(try fm.contentsOfDirectory(atPath: run.path))
            guard names.contains("run.json"), names.isSubset(of: ["run.json", "video.mov", "landmarks.ndjson"]),
                  !fm.fileExists(atPath: quarantine.path) else { throw Failure.invalidTarget }
            try fm.moveItem(at: run, to: quarantine)
        }
        if fm.fileExists(atPath: quarantine.path) {
            try privateDirectory(quarantine)
            try fm.removeItem(at: quarantine)
        }
    }
}
