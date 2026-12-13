import Darwin
import Foundation

/// Deletes one app-listed recording using a receipt written before isolation.
/// All operations are serialized within the app.
enum LocalRecordingStore {
    enum Failure: Error { case invalidTarget, pendingDeletionMismatch }
    private static let lock = NSLock()
    private static let receiptPrefix = ".delete-recording-"
    private static let allowedFiles: Set<String> = ["run.json", "video.mov", "landmarks.ndjson"]

    private struct Entry: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int
        let type: UInt16
        let links: UInt16

        func sameDirectory(as other: Self) -> Bool {
            type == S_IFDIR && other.type == S_IFDIR && device == other.device && inode == other.inode
                && birthSeconds == other.birthSeconds && birthNanoseconds == other.birthNanoseconds
        }
    }

    private struct Receipt: Codable {
        let version: Int
        let name: String
        let root: Entry
        let directory: Entry
        let files: [String: Entry]
    }

    static func discard(_ run: URL, under root: URL, afterIsolation: () throws -> Void = {}) throws {
        lock.lock()
        defer { lock.unlock() }
        let root = root.standardizedFileURL
        let run = run.standardizedFileURL
        let name = run.lastPathComponent
        guard root.isFileURL, run.isFileURL, run.deletingLastPathComponent().path == root.path,
              validName(name), let rootEntry = try entry(root), rootEntry.type == S_IFDIR else {
            throw Failure.invalidTarget
        }
        let journal = receiptURL(root, name)
        let quarantine = quarantineURL(root, name)
        if try entry(journal) != nil {
            try resume(journal, root: root, rootEntry: rootEntry, afterIsolation: afterIsolation)
            return
        }
        guard try entry(quarantine) == nil else { throw Failure.pendingDeletionMismatch }
        guard let directory = try entry(run) else { return }
        guard directory.type == S_IFDIR else { throw Failure.invalidTarget }
        let files = try inventory(run)
        guard files["run.json"] != nil else { throw Failure.invalidTarget }
        let receipt = Receipt(version: 1, name: name, root: rootEntry, directory: directory, files: files)
        try JSONEncoder().encode(receipt).write(to: journal, options: [.atomic])
        try resume(journal, root: root, rootEntry: rootEntry, afterIsolation: afterIsolation)
    }

    /// Resume only recorded operations. Orphan quarantines are untouched.
    /// Invalid receipts are reported after processing independent receipts.
    static func recover(under root: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        let root = root.standardizedFileURL
        guard root.isFileURL else { throw Failure.invalidTarget }
        guard let rootEntry = try entry(root) else { return }
        guard rootEntry.type == S_IFDIR else { throw Failure.invalidTarget }
        let urls = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var firstError: Error?
        for url in urls where url.lastPathComponent.hasPrefix(receiptPrefix) {
            do { try resume(url, root: root, rootEntry: rootEntry, afterIsolation: {}) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    private static func resume(_ journal: URL, root: URL, rootEntry: Entry,
                               afterIsolation: () throws -> Void) throws {
        guard let journalEntry = try entry(journal), regular(journalEntry) else {
            throw Failure.pendingDeletionMismatch
        }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: journal))
        guard receipt.version == 1, validName(receipt.name), receipt.root.sameDirectory(as: rootEntry),
              journal.lastPathComponent == receiptURL(root, receipt.name).lastPathComponent,
              receipt.directory.type == S_IFDIR, receipt.files["run.json"] != nil,
              Set(receipt.files.keys).isSubset(of: allowedFiles), receipt.files.values.allSatisfy(regular) else {
            throw Failure.pendingDeletionMismatch
        }
        let run = root.appendingPathComponent(receipt.name, isDirectory: true)
        let quarantine = quarantineURL(root, receipt.name)
        if let original = try entry(run) {
            guard try entry(quarantine) == nil, original.sameDirectory(as: receipt.directory),
                  try inventory(run) == receipt.files else { throw Failure.pendingDeletionMismatch }
            try FileManager.default.moveItem(at: run, to: quarantine)
            try afterIsolation()
        }
        if let isolated = try entry(quarantine) {
            guard isolated.sameDirectory(as: receipt.directory) else { throw Failure.pendingDeletionMismatch }
            let remaining = try inventory(quarantine)
            // A prior interruption may have removed some of these exact entries.
            guard remaining.allSatisfy({ receipt.files[$0.key] == $0.value }) else {
                throw Failure.pendingDeletionMismatch
            }
            for (name, expected) in remaining {
                try unlinkFile(quarantine.appendingPathComponent(name), expected: expected)
            }
            guard try entry(quarantine)?.sameDirectory(as: receipt.directory) == true else {
                throw Failure.pendingDeletionMismatch
            }
            // rmdir refuses extra content. Never recursively remove a quarantine.
            guard Darwin.rmdir(quarantine.path) == 0 else { throw posixError() }
        }
        try unlinkFile(journal, expected: journalEntry)
    }

    private static func validName(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.contains("/") && name.count > 37
            && name.dropLast(36).last == "_" && UUID(uuidString: String(name.suffix(36))) != nil
    }

    private static func receiptURL(_ root: URL, _ name: String) -> URL {
        root.appendingPathComponent(receiptPrefix + name + ".json")
    }

    private static func quarantineURL(_ root: URL, _ name: String) -> URL {
        root.appendingPathComponent(".discard-" + name, isDirectory: true)
    }

    private static func regular(_ entry: Entry) -> Bool {
        entry.type == S_IFREG && entry.links == 1
    }

    private static func inventory(_ directory: URL) throws -> [String: Entry] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard Set(names).isSubset(of: allowedFiles) else { throw Failure.invalidTarget }
        var files: [String: Entry] = [:]
        for name in names {
            guard let file = try entry(directory.appendingPathComponent(name)), regular(file) else {
                throw Failure.invalidTarget
            }
            files[name] = file
        }
        return files
    }

    private static func unlinkFile(_ url: URL, expected: Entry) throws {
        guard try entry(url) == expected, regular(expected) else { throw Failure.pendingDeletionMismatch }
        guard Darwin.unlink(url.path) == 0 else { throw posixError() }
    }

    private static func entry(_ url: URL) throws -> Entry? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        return Entry(device: info.st_dev, inode: info.st_ino,
                     birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec,
                     type: info.st_mode & S_IFMT, links: info.st_nlink)
    }

    private static func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
