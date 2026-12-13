import Foundation

@main enum CountUpEvidenceSmoke {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let epochs = ["iphone": UUID(), "ipad": UUID()]
        func probe(_ slot: String, time: Double, drift: Double = 0, delay: Double = 0.020,
                   epoch: UUID? = nil, ready: Bool = true) -> CountUpEvidence.Probe {
            .init(slot: slot, epoch: epoch ?? epochs[slot]!, macSent: time, remoteReceived: time + 3.005 + drift,
                  remoteSent: time + 3.006 + drift, macReceived: time + delay, localWriterReady: ready)
        }
        var starting = CountUpEvidence.ClockLedger()
        precondition(!starting.canPrepare(epochs: epochs, now: 1))
        precondition(starting.record(probe("iphone", time: 1), expectedEpoch: epochs["iphone"]!))
        precondition(!starting.record(probe("ipad", time: 1, epoch: UUID()), expectedEpoch: epochs["ipad"]!))
        precondition(!starting.canPrepare(epochs: epochs, now: 1.1))
        precondition(starting.record(probe("ipad", time: 1, ready: false), expectedEpoch: epochs["ipad"]!))
        precondition(!starting.canPrepare(epochs: epochs, now: 1.1))
        precondition(starting.record(probe("ipad", time: 1.05), expectedEpoch: epochs["ipad"]!))
        precondition(starting.canPrepare(epochs: epochs, now: 1.1))
        precondition(!starting.canPrepare(epochs: epochs, now: 15))
        var slow = CountUpEvidence.ClockLedger()
        let highDelay = probe("iphone", time: 1, delay: 0.2)
        precondition(slow.record(highDelay, expectedEpoch: epochs["iphone"]!))
        precondition(slow.status(slot: "iphone", epoch: epochs["iphone"]!, now: 1.3) == .slow)

        let id = UUID()
        let plan = CountUpEvidence.Plan(schemaVersion: 1, id: id, composition: .init(side: "iphone", front: "ipad",
            boardAndScoringVisible: true, safePlacementAndAllViewsChecked: true),
            scheduledStartMacSeconds: 5, expectedThrows: 24, epochs: epochs)
        let archive = CountUpEvidence.Archive(folder: root.appendingPathComponent("complete"))
        var capture = try CountUpEvidence.Capture(plan: plan, archive: archive, ledger: starting, checkedAt: 1.1)
        let start = 6.0
        func event(_ input: CountUpCore.Input, at time: Double, suffix: String) -> CountUpCore.Event {
            .init(gameID: id.uuidString, evidence: .init(eventID: suffix, source: .scoringDisplay,
                observedAt: UInt64((time * 1_000_000_000).rounded())), input: input)
        }
        func observe(_ input: CountUpCore.Input, at time: Double, suffix: String, finish: Bool = false) throws {
            let finished = try capture.observeScore(event(input, at: time, suffix: suffix))
            precondition(finished == finish)
        }
        try observe(.start, at: start, suffix: "start")
        let opening = [0, 20, 20, 20, 0, 20]
        var total = 0
        var references: [CountUpHistory.ScoreRow] = []
        for index in 0..<24 {
            let time = start + 4 * Double(index + 1)
            let pos = CountUpCore.Position(round: index / 3 + 1, throwInRound: index % 3 + 1)
            let points = index < 6 ? opening[index] : 20
            total += points
            references.append(.init(position: pos, points: points))
            try capture.probe(probe("iphone", time: time, drift: index > 20 ? 0.050 : 0), authenticatedEpoch: epochs["iphone"]!)
            if index < 19 {
                try capture.probe(probe("ipad", time: time), authenticatedEpoch: epochs["ipad"]!)
            }
            try observe(.throwObserved(order: .known(pos), score: .points(points)), at: time + 0.2, suffix: "score-\(index)")
            try capture.append(.init(kind: .sideRelease, macSeconds: time + 0.3, slot: "iphone", payload: Data([1])))
            if pos.throwInRound == 3 {
                try observe(.collectionStarted(round: pos.round), at: time + 1, suffix: "out-\(index)")
                try observe(.collectionCompleted(round: pos.round), at: time + 2, suffix: "in-\(index)")
            }
        }
        try capture.probe(probe("iphone", time: 80), authenticatedEpoch: epochs["iphone"]!) // A late old request.
        try capture.probe(probe("iphone", time: 104, epoch: UUID()), authenticatedEpoch: epochs["iphone"]!)
        try observe(.finish(displayedTotal: total), at: 105, suffix: "finish", finish: true)
        precondition(capture.candidateCount == 24 && total == 440)
        try capture.stop(at: 105)
        let files = ["mac.mov", "mac-timing.json", "iphone-video.mov", "iphone-landmarks.ndjson", "iphone-run.json",
                     "ipad-video.mov", "ipad-landmarks.ndjson", "ipad-run.json"]
        try capture.seal(end: .finishCandidate, files: files)
        let summary = try archive.summary()
        precondition(summary.mediaComplete == true)
        precondition(summary.clocksAtStop["iphone"] == .discontinuous && summary.clocksAtStop["ipad"] == .stale)
        let original = try archive.events()
        precondition(original.filter { $0.kind == .sideRelease }.count == 24)
        precondition(!original.contains { $0.probe?.macSent == 80 || $0.probe?.macSent == 104 })
        let reference = CountUpEvidence.Reference(gameID: id, referenceID: "synthetic-independent-review", rows: references)
        let report = try CountUpEvidence.replay(archive, reference: reference)
        precondition(report.rows.count == 24 && report.rows.allSatisfy { $0.candidatePoints == $0.referencePoints })
        let revised = try CountUpEvidence.replay(archive, reference: reference, revisedCandidates: [], candidateRevision: "no-layout-v2")
        precondition(revised.rows.allSatisfy { $0.candidatePoints == nil } && revised.id != report.id)
        let reread = try archive.events()
        precondition(reread == original)

        let fallbackArchive = CountUpEvidence.Archive(folder: root.appendingPathComponent("no-layout"))
        var fallback = try CountUpEvidence.Capture(plan: plan, archive: fallbackArchive, ledger: starting, checkedAt: 1.1)
        try fallback.append(.init(kind: .aggregateScore, macSeconds: 9, total: 20))
        let falseFinish = try fallback.observeScore(event(.finish(displayedTotal: total), at: 105, suffix: "unsupported"))
        precondition(!falseFinish && fallback.candidateCount == 0)
        let deadline = plan.scheduledStartMacSeconds + CountUpEvidence.maximumSeconds
        try fallback.probe(probe("iphone", time: deadline - 2), authenticatedEpoch: epochs["iphone"]!)
        try fallback.probe(probe("iphone", time: deadline + 29), authenticatedEpoch: epochs["iphone"]!)
        try fallback.append(.init(kind: .aggregateScore, macSeconds: deadline, total: 440))
        try fallback.stop(at: deadline + 30)
        try fallback.seal(end: .durationLimit, files: files.filter { $0 != "ipad-video.mov" })
        let fallbackSummary = try fallbackArchive.summary()
        precondition(fallbackSummary.stoppedAtMacSeconds == deadline && fallbackSummary.mediaComplete == false)
        precondition(fallbackSummary.clocksAtStop["iphone"] == .observed)
        let fallbackEvents = try fallbackArchive.events()
        precondition(fallbackEvents.allSatisfy { $0.macSeconds < deadline })
        let fallbackReport = try CountUpEvidence.replay(fallbackArchive, reference: reference)
        precondition(fallbackSummary.end == .durationLimit && fallbackReport.rows.allSatisfy { $0.candidatePoints == nil })
        let failureArchive = CountUpEvidence.Archive(folder: root.appendingPathComponent("interrupted"))
        var failed = try CountUpEvidence.Capture(plan: plan, archive: failureArchive, ledger: starting, checkedAt: 1.1)
        let extra = CountUpEvidence.Segment(schemaVersion: 1, id: id, index: 1, events: original)
        do {
            _ = try failureArchive.save(extra, remaining: 1)
            preconditionFailure("Observation quota allowed another segment")
        } catch EvidenceRecordingPolicy.StorageFailure.observationBudget {}
        try failed.stop(at: 500)
        try failed.seal(end: .storageFailed, files: files)
        let failedSummary = try failureArchive.summary()
        precondition(failedSummary.segmentCount == 1 && failedSummary.mediaComplete == false)
        let beforeFailure = try archive.events()
        precondition(beforeFailure == original)
        print("Evidence capture: 24 candidate throws / 440 points; independent replay; late clock excluded; missing video and quota failure survived reread")
    }
}
