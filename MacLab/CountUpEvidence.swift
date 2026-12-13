import Foundation

/// A capture used to build independent references. It never produces coaching history.
struct CountUpEvidence {
    static let maximumSeconds = EvidenceRecordingPolicy.duration
    static let recoverySeconds = 180.0
    static let probePeriod = 5.0
    static let maximumProbeAge = 12.0
    static let maximumRoundTrip = 0.100

    struct Composition: Codable, Equatable {
        let side: String
        let front: String
        let boardAndScoringVisible: Bool
        let safePlacementAndAllViewsChecked: Bool

        var ready: Bool {
            Set([side, front]) == Set(["iphone", "ipad"]) && boardAndScoringVisible && safePlacementAndAllViewsChecked
        }
    }

    /// An observation of one authenticated exchange, with no asserted bound between probes.
    struct Probe: Codable, Equatable {
        let slot: String
        let epoch: UUID
        let macSent: Double
        let remoteReceived: Double
        let remoteSent: Double
        let macReceived: Double
        let localWriterReady: Bool

        var offset: ClosedRange<Double>? {
            guard [macSent, remoteReceived, remoteSent, macReceived].allSatisfy({ $0.isFinite && $0 >= 0 }),
                  macSent <= macReceived, remoteReceived <= remoteSent else { return nil }
            let lower = remoteSent - macReceived
            let upper = remoteReceived - macSent
            guard lower <= upper else { return nil }
            return lower...upper
        }

        var roundTrip: Double? { offset.map { $0.upperBound - $0.lowerBound } }
    }

    enum ClockState: String, Codable { case observed, missing, stale, slow, discontinuous }

    struct ClockLedger {
        private(set) var latest: [String: Probe] = [:]
        private var discontinuities: Set<String> = []

        mutating func record(_ probe: Probe, expectedEpoch: UUID) -> Bool {
            guard ["iphone", "ipad"].contains(probe.slot), probe.epoch == expectedEpoch,
                  let interval = probe.offset else { return false }
            if let previous = latest[probe.slot], previous.epoch == probe.epoch {
                guard probe.macSent > previous.macSent, probe.macReceived >= previous.macReceived,
                      probe.remoteReceived >= previous.remoteSent else { return false }
                if let prior = previous.offset, !prior.overlaps(interval) { discontinuities.insert(probe.slot) }
            } else {
                discontinuities.remove(probe.slot)
            }
            latest[probe.slot] = probe
            return true
        }

        func status(slot: String, epoch: UUID, now: Double) -> ClockState {
            guard let probe = latest[slot], probe.epoch == epoch, let rtt = probe.roundTrip,
                  now >= probe.macReceived else { return .missing }
            guard now - probe.macReceived <= CountUpEvidence.maximumProbeAge else { return .stale }
            if discontinuities.contains(slot) { return .discontinuous }
            return rtt <= CountUpEvidence.maximumRoundTrip ? .observed : .slow
        }

        func canPrepare(epochs: [String: UUID], now: Double) -> Bool {
            Set(epochs.keys) == Set(["iphone", "ipad"]) && epochs.allSatisfy { slot, epoch in
                status(slot: slot, epoch: epoch, now: now) == .observed && latest[slot]?.localWriterReady == true
            }
        }
    }

    struct Plan: Codable {
        let schemaVersion: Int
        let id: UUID
        let composition: Composition
        let scheduledStartMacSeconds: Double
        let expectedThrows: Int
        let epochs: [String: UUID]
    }

    enum End: String, Codable { case finishCandidate, durationLimit, operatorStop, captureFailed, sourceLost, storageFailed }

    struct Summary: Codable {
        let schemaVersion: Int
        let id: UUID
        let end: End
        let stoppedAtMacSeconds: Double
        let savedFiles: [String]
        let clocksAtStop: [String: ClockState]
        let segmentCount: Int
        var mediaComplete: Bool? = nil
    }

    struct Event: Codable, Equatable {
        enum Kind: String, Codable { case clockProbe, score, aggregateScore, sideRelease, posePacket }
        let kind: Kind
        let macSeconds: Double
        var probe: Probe? = nil
        var score: CountUpCore.Event? = nil
        var total: Int? = nil
        var slot: String? = nil
        var payload: Data? = nil
    }

    struct Segment: Codable {
        let schemaVersion: Int
        let id: UUID
        let index: Int
        let events: [Event]
    }

    struct Archive {
        let folder: URL

        var storage: ObservationArchive { .init(root: folder) }

        func prepare(_ plan: Plan) throws {
            try storage.store(plan, at: folder.appendingPathComponent("evidence-plan.json"), checkSize: checkManifest)
        }

        func plan() throws -> Plan {
            try storage.load(Plan.self, from: folder.appendingPathComponent("evidence-plan.json"))
        }

        func save(_ segment: Segment, remaining: Int64) throws -> Int64 {
            var storedBytes: Int64 = 0
            try storage.store(segment, at: segmentURL(segment.index), allowExisting: false) { bytes in
                guard bytes <= remaining else { throw EvidenceRecordingPolicy.StorageFailure.observationBudget }
                try EvidenceRecordingPolicy.requireSpace(at: folder, bytes: EvidenceRecordingPolicy.freeFloor + bytes)
                storedBytes = bytes
            }
            return storedBytes
        }

        func finish(_ summary: Summary) throws {
            try storage.store(summary, at: folder.appendingPathComponent("evidence-summary.json"), checkSize: checkManifest)
        }

        private func checkManifest(_ bytes: Int64) throws {
            guard bytes <= EvidenceRecordingPolicy.manifestBytes else { throw EvidenceRecordingPolicy.StorageFailure.manifestBudget }
            // The recording reserve can still be used to leave a small terminal manifest.
            try EvidenceRecordingPolicy.requireSpace(at: folder, bytes: bytes)
        }

        func summary() throws -> Summary {
            try storage.load(Summary.self, from: folder.appendingPathComponent("evidence-summary.json"))
        }

        func events() throws -> [Event] {
            let scope = try plan()
            let end = try summary()
            guard scope.id == end.id, (0...100_000).contains(end.segmentCount) else { throw Failure.invalidEvidence }
            return try (0..<end.segmentCount).flatMap { index -> [Event] in
                let value = try storage.load(Segment.self, from: segmentURL(index))
                guard value.id == scope.id, value.index == index else { throw Failure.invalidEvidence }
                return value.events
            }
        }

        private func segmentURL(_ index: Int) -> URL {
            folder.appendingPathComponent("candidate-segments", isDirectory: true)
                .appendingPathComponent(String(index) + ".json")
        }

        func saveReplay(_ result: Replay) throws {
            try storage.store(result, at: folder.appendingPathComponent("replay", isDirectory: true)
                .appendingPathComponent(result.id.uuidString + ".json"))
        }
    }

    struct Capture {
        let plan: Plan
        let archive: Archive
        private(set) var ledger: ClockLedger
        private(set) var segmentIndex = 0
        private(set) var stoppedAt: Double?
        private var events: [Event] = []
        private var observationBytes: Int64 = 0
        private var game: CountUpCore

        init(plan: Plan, archive: Archive, ledger: ClockLedger, checkedAt: Double) throws {
            guard plan.composition.ready, ledger.canPrepare(epochs: plan.epochs, now: checkedAt),
                  plan.expectedThrows == CountUpCore.throwCount, plan.scheduledStartMacSeconds.isFinite,
                  plan.scheduledStartMacSeconds > checkedAt else { throw Failure.notReady }
            self.plan = plan
            self.archive = archive
            self.ledger = ledger
            game = .init(gameID: plan.id.uuidString)
            try archive.prepare(plan)
            for probe in ledger.latest.values.sorted(by: { $0.slot < $1.slot }) {
                events.append(.init(kind: .clockProbe, macSeconds: probe.macReceived, probe: probe))
            }
            try flush()
        }

        var candidateCount: Int { game.throwsInOrder.count }
        private var deadline: Double { plan.scheduledStartMacSeconds + CountUpEvidence.maximumSeconds }

        mutating func probe(_ probe: Probe, authenticatedEpoch: UUID) throws {
            guard stoppedAt == nil, probe.macReceived < deadline, plan.epochs[probe.slot] == authenticatedEpoch,
                  ledger.record(probe, expectedEpoch: authenticatedEpoch) else { return }
            try append(.init(kind: .clockProbe, macSeconds: probe.macReceived, probe: probe))
        }

        mutating func append(_ event: Event) throws {
            guard stoppedAt == nil, event.macSeconds.isFinite,
                  event.macSeconds < deadline else { return }
            events.append(event)
            if events.count >= 90 { try flush() }
        }

        /// A registered score reader can stop the record only after 24 ordered individual scores and Finish.
        mutating func observeScore(_ event: CountUpCore.Event, receivedAt: Double? = nil) throws -> Bool {
            let at = receivedAt ?? Double(event.evidence.observedAt) / 1_000_000_000
            guard stoppedAt == nil, at.isFinite, at >= plan.scheduledStartMacSeconds,
                  at < deadline,
                  event.gameID == plan.id.uuidString, event.evidence.source == .scoringDisplay else { return false }
            try append(.init(kind: .score, macSeconds: at, score: event))
            _ = game.accept(event)
            return game.phase == .finished && game.reportedFinalTotal != nil && game.reconciledTotal != nil
        }

        mutating func stop(at time: Double) throws {
            guard stoppedAt == nil else { return }
            stoppedAt = min(time, deadline)
            try flush()
        }

        mutating func flush() throws {
            guard !events.isEmpty else { return }
            let segment = Segment(schemaVersion: 1, id: plan.id, index: segmentIndex, events: events)
            events.removeAll(keepingCapacity: true)
            // If this write fails, the terminal summary can still describe the committed prefix.
            observationBytes += try archive.save(segment, remaining: EvidenceRecordingPolicy.observationsBytes - observationBytes)
            segmentIndex += 1
        }

        mutating func seal(end: End, files: [String]) throws {
            guard let stoppedAt else { throw Failure.invalidEvidence }
            try flush()
            let states = plan.epochs.mapValues { _ in ClockState.missing }
            var snapshot = states
            for (slot, epoch) in plan.epochs { snapshot[slot] = ledger.status(slot: slot, epoch: epoch, now: stoppedAt) }
            let expected = Set(["mac.mov", "mac-timing.json"] + ["iphone", "ipad"].flatMap { device in
                ["video.mov", "run.json", "landmarks.ndjson"].map { device + "-" + $0 }
            })
            let interrupted = [.captureFailed, .sourceLost, .storageFailed].contains(end)
            try archive.finish(.init(schemaVersion: 1, id: plan.id, end: end, stoppedAtMacSeconds: stoppedAt,
                savedFiles: files.sorted(), clocksAtStop: snapshot, segmentCount: segmentIndex,
                mediaComplete: !interrupted && expected.isSubset(of: Set(files))))
        }
    }

    enum Failure: Error { case notReady, invalidEvidence, invalidReference }

    /// Record readings independently from the original scoring view. The identifier names the reviewer/source.
    struct Reference: Codable {
        let gameID: UUID
        let referenceID: String
        let rows: [CountUpHistory.ScoreRow]
    }

    struct Replay: Codable {
        struct Row: Codable {
            let position: CountUpCore.Position
            let candidatePoints: Int?
            let referencePoints: Int
        }
        let schemaVersion: Int
        let id: UUID
        let gameID: UUID
        let referenceID: String
        var candidateRevision: String? = nil
        let rows: [Row]
        let sourceSummary: Summary
    }

    static func replay(_ archive: Archive, reference: Reference, revisedCandidates: [CountUpCore.Event]? = nil,
                       candidateRevision: String? = nil) throws -> Replay {
        let plan = try archive.plan()
        let summary = try archive.summary()
        let positions = reference.rows.map(\.position)
        guard reference.gameID == plan.id, !reference.referenceID.isEmpty,
              reference.rows.count == CountUpCore.throwCount, Set(positions).count == CountUpCore.throwCount,
              reference.rows.allSatisfy({ $0.position.throwInGame != nil && (0...60).contains($0.points) }),
              revisedCandidates == nil || candidateRevision?.isEmpty == false else { throw Failure.invalidReference }
        let originals = try archive.events()
        let proposed = revisedCandidates ?? originals.compactMap(\.score)
        var game = CountUpCore(gameID: plan.id.uuidString)
        for event in proposed where event.evidence.source == .scoringDisplay { _ = game.accept(event) }
        let candidates = Dictionary(uniqueKeysWithValues: game.throwsInOrder.map { ($0.position, $0.score.points) })
        let result = Replay(schemaVersion: 1, id: UUID(), gameID: plan.id, referenceID: reference.referenceID,
            candidateRevision: candidateRevision, rows: reference.rows.sorted { $0.position < $1.position }.map {
                .init(position: $0.position, candidatePoints: candidates[$0.position] ?? nil, referencePoints: $0.points)
            }, sourceSummary: summary)
        try archive.saveReplay(result)
        return result
    }
}
