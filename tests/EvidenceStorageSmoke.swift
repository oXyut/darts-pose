import Foundation

@main enum EvidenceStorageSmoke {
    static func main() throws {
        typealias Policy = EvidenceRecordingPolicy
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let run = UUID()
        let upper = Policy.videoBytes - Policy.videoHeadroom
        try Policy.validateVideoProgress(upper - 1)
        do {
            try Policy.validateVideoProgress(upper)
            preconditionFailure("Took another frame inside encoder reserve")
        } catch Policy.StorageFailure.videoBudget {}
        do {
            try Policy.requireSpace(at: root, bytes: Int64.max)
            preconditionFailure("Started despite insufficient capacity")
        } catch Policy.StorageFailure.lowSpace {}
        for name in ["video.mov", "landmarks.ndjson", "run.json"] {
            let limit = Policy.limit(for: name)!
            let url = root.appendingPathComponent(name)
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: UInt64(limit))
            let finalSize = try Policy.requireTransferable(url, name: name)
            precondition(finalSize == limit)
            precondition(Policy.Offer(name: Policy.Offer(run: run, file: name, bytes: limit).name)?.bytes == limit)
            try file.truncate(atOffset: UInt64(limit + 1))
            try file.close()
            precondition((try? Policy.requireTransferable(url, name: name)) == nil)
            precondition(Policy.Offer(name: Policy.Offer(run: run, file: name, bytes: limit + 1).name) == nil)
        }
        let offer = Policy.Offer(run: run, file: "run.json", bytes: Policy.manifestBytes)
        let incoming = try Policy.IncomingFile(directory: root, offer: offer)
        try incoming.append(Data(count: Int(offer.bytes - 1)))
        do {
            try incoming.append(Data(count: 2))
            preconditionFailure("Out-of-contract write to Mac staging")
        } catch Policy.StorageFailure.transferLimit {}
        let before = try Policy.fileBytes(incoming.url)
        precondition(before == offer.bytes - 1)
        try incoming.append(Data([1]))
        try incoming.finish()
        let actual = try Policy.requireTransferable(incoming.url, name: "run.json")
        precondition(actual == offer.bytes)
        let short = try Policy.IncomingFile(directory: root, offer: offer)
        try short.append(Data(count: 2))
        precondition((try? short.finish()) == nil)
        short.discard()
        precondition(!fm.fileExists(atPath: short.url.path))
        precondition(fm.fileExists(atPath: incoming.url.path))

        let zero = Policy.Offer(run: run, file: "landmarks.ndjson", bytes: 0)
        let noPose = try Policy.IncomingFile(directory: root, offer: zero)
        try noPose.finish()
        precondition(Policy.Offer(name: zero.name) != nil)
        precondition(Policy.Offer(name: Policy.Offer(run: run, file: "video.mov", bytes: 0).name) == nil)

        var cadence = Policy.FrameBudget()
        var count = 0
        for i in 0...72000 where cadence.admit(at: 100 + Double(i) / 100) { count += 1 }
        precondition(count == 21_600)
#if POSE_COUNTUP_VERIFICATION
        precondition(LabBuildScope.countUpVerification && !LabBuildScope.allowsExternalAI)
        precondition(!LabBuildScope.diagnostics && LabBuildScope.service == "pose-game-check")
        precondition(LabBuildScope.keychainService("peer") == "peer.countup-verification")
        precondition(LabBuildScope.directory(in: root).lastPathComponent == "PoseTrackCountUpVerification")
#endif
        print("PASS: shared artifact limits, disk reserve, exclusive bounded temporary writes, short transfer, missing pose, frame cap, isolated route")
    }
}
