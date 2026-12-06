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

    mutating func arm(_ slot: LabSlot, id: UUID) {
        guard id == self.id, !committed else { return }
        armed.insert(slot)
    }

    mutating func commit(now: Double, connected: Set<LabSlot>) -> Bool {
        let all = Set(LabSlot.allCases)
        guard !committed, armed == all, connected == all,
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
