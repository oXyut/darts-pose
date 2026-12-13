import Foundation

/// Local JSON snapshots. Raw source batches and alternate feature revisions use ObservationArchive.
struct CountUpHistory {
    struct ScoreRow: Codable, Equatable {
        let position: CountUpCore.Position
        let points: Int
    }

    struct ViewCoverage: Codable, Equatable {
        let view: ObservationArchive.View
        let expectedSlots: Int?
        let savedSlots: Int
        let documentedDrops: Int
        let unverifiedSlots: Int
        let lastExpectedMacSeconds: Double?
        let lastSavedMacSeconds: Double?

        var complete: Bool { expectedSlots.map { $0 > 0 && savedSlots == $0 } ?? false }
    }

    struct LiveEvidence: Codable, Equatable {
        let end: String
        let independentlyAgreed: Bool
        let referenceSource: String
        let reference: [ScoreRow]
        let rawBatchIDs: [UUID]
        let originalsCoverAllViews: Bool
        let captureFilesComplete: Bool
        var coverage: [ViewCoverage]? = nil

        var originalsComplete: Bool {
            guard let coverage, coverage.count == 3, Set(coverage.map(\.view)).count == 3 else { return false }
            return coverage.allSatisfy(\.complete)
        }
    }

    struct Game: Codable, Equatable {
        let schemaVersion: Int
        let gameID: UUID
        let recordingID: UUID
        let configuration: CountUpIntegration.Configuration
        let scoreEvents: [CountUpCore.Event]
        let scoreRows: [CountUpCore.ThrowRecord]
        let measurements: [CountUpIntegration.Measurement]
        let comparisonRecords: [CoachingEvidence.Throw]
        let reportedFinalTotal: Int?
        let reconciledTotal: Int?
        let live: LiveEvidence?

        var eligibleForCoaching: Bool {
            reconciledTotal != nil && (live.map { $0.captureFilesComplete && $0.originalsComplete } ?? true)
        }
    }

    struct Presentation: Codable, Equatable {
        let schemaVersion: Int
        let gameID: UUID
        let position: CountUpCore.Position
        let advice: CountUpIntegration.Advice
        let impactUS: ThrowEventMatcher.Interval
        let playerID: String
    }

    enum Provenance: String, Codable { case independentlyObserved, synthetic, appReported }

    enum Channel: String { case screen, audio }

    struct FirstExposure: Codable, Equatable {
        let schemaVersion: Int
        let provenance: Provenance
        let timeUS: ThrowEventMatcher.Interval
    }

    struct TimingEvidence: Codable, Equatable {
        let schemaVersion: Int
        let provenance: Provenance
        let firstScreenUS: ThrowEventMatcher.Interval?
        let firstAudioUS: ThrowEventMatcher.Interval?
        let result: CoachingPresentationTiming.Result
    }

    let archive: ObservationArchive

    init(root: URL) { archive = .init(root: root) }

    // Save occurs only after observed Finish. A partial Finish remains inspectable with
    // its missing positions and unresolved source events and is excluded from comparison.
    @discardableResult
    func save(_ session: CountUpIntegration, live: LiveEvidence? = nil) throws -> Game {
        guard session.score.phase == .finished || live != nil else { throw CountUpIntegration.Failure.notFinished }
        let score = session.score
        let game = Game(schemaVersion: 1, gameID: session.gameID, recordingID: session.recordingID,
            configuration: session.configuration, scoreEvents: session.events, scoreRows: score.throwsInOrder,
            measurements: session.measurements.values.sorted { $0.position < $1.position },
            comparisonRecords: session.comparisonRecords.map(\.evidence), reportedFinalTotal: score.reportedFinalTotal,
            reconciledTotal: score.reportedFinalTotal == nil || live?.independentlyAgreed == false ? nil : score.reconciledTotal,
            live: live)
        try archive.store(game, at: gameURL(game.gameID))
        return game
    }

    func game(_ id: UUID) throws -> Game {
        let game = try archive.load(Game.self, from: gameURL(id))
        guard game.gameID == id, Set(game.measurements.map(\.position)).count == game.measurements.count,
              Set(game.scoreRows.map(\.position)).count == game.scoreRows.count,
              game.comparisonRecords.count == game.scoreRows.count,
              game.comparisonRecords.allSatisfy({ $0.gameID == id && $0.conditions == game.configuration.conditions })
        else { throw ObservationArchive.Failure.invalidInput }
        return game
    }

    func games() throws -> [Game] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: gamesDirectory,
                includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return try files.compactMap {
            guard $0.pathExtension == "json", let id = UUID(uuidString: $0.deletingPathExtension().lastPathComponent)
                else { return nil }
            return try game(id)
        }.sorted { $0.gameID.uuidString < $1.gameID.uuidString }
    }

    /// Publish before dispatch, so a crash during either channel cannot reset first exposure.
    /// The return value is true only for the first reservation of this content for this player.
    func reserveFirstPresentation(_ presentation: Presentation) throws -> Bool {
        try archive.store(presentation, at: exposureURL(presentation), allowExisting: false)
    }

    /// Save each channel as soon as its first exposure is known, including partial attempts.
    func recordFirstExposure(_ timeUS: ThrowEventMatcher.Interval, channel: Channel, provenance: Provenance,
                             for presentation: Presentation) throws {
        try requireReservation(presentation)
        guard timeUS.lowerBound >= 0 else { throw ObservationArchive.Failure.invalidInput }
        try archive.store(FirstExposure(schemaVersion: 1, provenance: provenance, timeUS: timeUS),
                          at: exposureURL(presentation, channel: channel))
    }

    func firstExposure(_ presentation: Presentation, channel: Channel) throws -> FirstExposure {
        try archive.load(FirstExposure.self, from: exposureURL(presentation, channel: channel))
    }

    func timing(_ presentation: Presentation) throws -> TimingEvidence {
        try archive.load(TimingEvidence.self, from: timingURL(presentation))
    }

    func saveTiming(_ timing: TimingEvidence, for presentation: Presentation) throws {
        try requireReservation(presentation)
        if let screen = timing.firstScreenUS {
            try recordFirstExposure(screen, channel: .screen, provenance: timing.provenance, for: presentation)
        }
        if let audio = timing.firstAudioUS {
            try recordFirstExposure(audio, channel: .audio, provenance: timing.provenance, for: presentation)
        }
        try archive.store(timing, at: timingURL(presentation))
    }

    private func requireReservation(_ presentation: Presentation) throws {
        let reserved = try archive.load(Presentation.self, from: exposureURL(presentation))
        guard reserved == presentation else { throw ObservationArchive.Failure.conflict }
    }

    private var gamesDirectory: URL { archive.root.appendingPathComponent("count-up-games", isDirectory: true) }

    private func gameURL(_ id: UUID) -> URL {
        gamesDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    private func exposureURL(_ presentation: Presentation) -> URL {
        let key = Data(presentation.playerID.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        return archive.root.appendingPathComponent("coaching-exposures", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
            .appendingPathComponent(presentation.advice.contentID + ".json")
    }

    private func exposureURL(_ presentation: Presentation, channel: Channel) -> URL {
        exposureURL(presentation).deletingPathExtension().appendingPathExtension(channel.rawValue + ".json")
    }

    private func timingURL(_ presentation: Presentation) -> URL {
        exposureURL(presentation).deletingPathExtension().appendingPathExtension("timing.json")
    }
}

extension CountUpHistory.Presentation {
    enum Audio {
        case audibleEnd(ThrowEventMatcher.Interval)
        case endUnknown
        case interrupted
        case skipped
    }

    struct Stance {
        let gameID: UUID
        let position: CountUpCore.Position
        let startUS: ThrowEventMatcher.Interval?
    }

    /// Outward rounding preserves uncertainty across the matcher's µs and timing module's ms.
    func assessTiming(screenUS: ThrowEventMatcher.Interval?, audioStartUS: ThrowEventMatcher.Interval?,
                      audio: Audio, nextStance: Stance?, noLaterThrowConfirmed: Bool,
                      provenance: CountUpHistory.Provenance) throws -> CountUpHistory.TimingEvidence {
        func milliseconds(_ interval: ThrowEventMatcher.Interval) throws -> ClosedRange<Int64> {
            guard interval.lowerBound >= 0 else { throw CoachingPresentationTiming.InputError.invalidTimestamp }
            let hi = interval.upperBound
            return (interval.lowerBound / 1_000)...(hi / 1_000 + (hi % 1_000 == 0 ? 0 : 1))
        }
        let next: CoachingPresentationTiming.NextThrow
        if let stance = nextStance, stance.gameID == gameID,
           let index = position.throwInGame, stance.position.throwInGame == index + 1 {
            next = try stance.startUS.map { .stanceStart(try milliseconds($0)) } ?? .stanceStartUnknown
        } else {
            next = noLaterThrowConfirmed ? .noneInGame : .stanceStartUnknown
        }
        let end: CoachingPresentationTiming.AudioAttempt
        switch audio {
        case .audibleEnd(let time): end = .audibleEnd(try milliseconds(time))
        case .endUnknown: end = .endUnknown
        case .interrupted: end = .interrupted
        case .skipped: end = .skipped
        }
        let result = try CoachingPresentationTiming.evaluate(impactMS: milliseconds(impactUS),
            screenMS: screenUS.map(milliseconds), audio: end, nextThrow: next)
        return .init(schemaVersion: 1, provenance: provenance, firstScreenUS: screenUS,
                     firstAudioUS: audioStartUS, result: result)
    }
}
