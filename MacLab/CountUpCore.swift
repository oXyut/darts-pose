/// One Count Up game. Feed normalized observations through `accept`; each game gets a new core.
struct CountUpCore {
    static let roundCount = 8
    static let throwsPerRound = 3
    static let throwCount = roundCount * throwsPerRound

    enum Source: Codable, Equatable {
        case scoringDisplay
        case throwDetection
        case gameControl
    }

    struct Evidence: Codable, Equatable {
        /// Stable across delivery retries and unique within the game, including across sources.
        let eventID: String
        let source: Source
        /// Observation time in nanoseconds on the game's shared monotonic clock.
        let observedAt: UInt64
    }

    struct Position: Codable, Hashable, Comparable {
        let round: Int
        let throwInRound: Int

        fileprivate var isValid: Bool {
            (1...CountUpCore.roundCount).contains(round)
                && (1...CountUpCore.throwsPerRound).contains(throwInRound)
        }

        /// One-based index within the game; available for positions accepted by the core.
        var throwInGame: Int? {
            guard isValid else { return nil }
            return (round - 1) * CountUpCore.throwsPerRound + throwInRound
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.round, lhs.throwInRound) < (rhs.round, rhs.throwInRound)
        }
    }

    enum ThrowOrder: Codable, Equatable {
        case known(Position)
        case unknown(round: Int?)
    }

    enum MissingScore: Codable, Equatable {
        case notObserved
        case displayUnavailable
    }

    enum ObservedScore: Codable, Equatable {
        case points(Int)
        case unknown(MissingScore)
    }

    enum StopReason: Codable, Equatable {
        case operatorStopped
        case recordingLimit
        case disconnected
        case other
    }

    enum Input: Codable, Equatable {
        case start
        case throwObserved(order: ThrowOrder, score: ObservedScore)
        /// A total update with no individual scores for the affected throws.
        case aggregateOnly(round: Int?, displayedTotal: Int)
        case scoreDisplayAvailability(isVisible: Bool)
        case collectionStarted(round: Int)
        case collectionCompleted(round: Int)
        case finish(displayedTotal: Int?)
        case stop(StopReason)
    }

    struct Event: Codable, Equatable {
        let gameID: String
        let evidence: Evidence
        let input: Input
    }

    enum Phase: Codable, Equatable {
        case waitingForStart
        case receivingThrows(round: Int)
        case roundEnded(round: Int)
        case collecting(round: Int)
        case awaitingFinish
        case finished
        case stopped(StopReason)
    }

    enum UnmatchedReason: Codable, Equatable {
        case unknownThrowOrder
        case aggregateOnly
        case invalidThrowPosition
        case outsideRoundWindow
        case scoreFromNonScoringSource
        case invalidScore
        case conflictingScores
        case conflictingEventID
        case finalTotalMismatch(expectedFromThrows: Int, displayed: Int)
    }

    enum Rejection: Equatable {
        case differentGame
        case gameNotStarted
        case gameEnded
        case unexpectedTransition
        case staleObservation
        case scoreFromNonScoringSource
        case invalidScore
    }

    enum Disposition: Equatable {
        case accepted
        case unchanged
        case duplicate
        case unmatched(UnmatchedReason)
        case rejected(Rejection)
    }

    struct UnmatchedEvent: Codable, Equatable {
        let event: Event
        let reason: UnmatchedReason
    }

    struct ScoreEvidence: Codable, Equatable {
        let points: Int
        let evidence: Evidence
    }

    enum ThrowScore: Codable, Equatable {
        case unknown(MissingScore)
        case confirmed(ScoreEvidence)
        case conflicting(first: ScoreEvidence, second: ScoreEvidence)

        var points: Int? {
            guard case let .confirmed(score) = self else { return nil }
            return score.points
        }
    }

    struct ThrowRecord: Codable, Equatable {
        let position: Position
        let firstEvidence: Evidence
        fileprivate(set) var score: ThrowScore
    }

    private struct RoundWindow {
        let openedAt: UInt64
        var closedAt: UInt64?
        var latestThrowAt: UInt64?

        func contains(_ time: UInt64) -> Bool {
            time >= openedAt && closedAt.map { time < $0 } != false
        }
    }

    let gameID: String
    private(set) var phase: Phase = .waitingForStart
    private(set) var isScoreDisplayVisible: Bool?
    private(set) var reportedFinalTotal: Int?
    private(set) var unmatchedEvents: [UnmatchedEvent] = []
    private var records: [Position: ThrowRecord] = [:]
    private var windows: [Int: RoundWindow] = [:]
    private var seenEvents: [String: Event] = [:]
    private var lastTransitionAt: UInt64?
    private var lastDisplayAt: UInt64?
    private var latestThrowAt: UInt64?

    init(gameID: String) {
        self.gameID = gameID
    }

    var throwsInOrder: [ThrowRecord] {
        records.values.sorted { $0.position < $1.position }
    }

    /// Remaining planned positions, including unplayed throws in a stopped game.
    var unfilledThrowSlots: Int {
        Self.throwCount - records.count
    }

    var knownPointsTotal: Int {
        records.values.compactMap { $0.score.points }.reduce(0, +)
    }

    /// The sum of 24 independently identified scores, once Finish has been observed.
    /// If Finish includes the displayed total, it must agree with the sum.
    var reconciledTotal: Int? {
        guard phase == .finished, allThrowsScored, unmatchedEvents.isEmpty else { return nil }
        return knownPointsTotal
    }

    mutating func accept(_ event: Event) -> Disposition {
        guard event.gameID == gameID else { return .rejected(.differentGame) }
        let evidence = event.evidence
        let ended = isEnded
        if let previous = seenEvents[evidence.eventID] {
            if previous == event { return .duplicate }
            if ended { return .rejected(.gameEnded) }
            return recordUnmatched(event, .conflictingEventID)
        }
        guard !ended else { return .rejected(.gameEnded) }

        if phase == .waitingForStart {
            guard event.input == .start else { return .rejected(.gameNotStarted) }
            seenEvents[evidence.eventID] = event
            windows[1] = RoundWindow(openedAt: evidence.observedAt)
            return transition(to: .receivingThrows(round: 1), at: evidence.observedAt)
        }

        seenEvents[evidence.eventID] = event
        switch event.input {
        case .start:
            return .rejected(.unexpectedTransition)
        case let .throwObserved(order, score):
            return acceptThrow(event, order: order, score: score)
        case let .aggregateOnly(round, displayedTotal):
            guard let startedAt = windows[1]?.openedAt, evidence.observedAt >= startedAt else {
                return .rejected(.staleObservation)
            }
            if let round, !(1...Self.roundCount).contains(round) {
                return recordUnmatched(event, .invalidThrowPosition)
            }
            guard evidence.source == .scoringDisplay else {
                return recordUnmatched(event, .scoreFromNonScoringSource)
            }
            guard Self.isValidTotal(displayedTotal) else {
                return recordUnmatched(event, .invalidScore)
            }
            return recordUnmatched(event, .aggregateOnly)
        case let .scoreDisplayAvailability(isVisible):
            return updateDisplay(isVisible, evidence: evidence)
        case let .collectionStarted(round):
            return beginCollection(round: round, at: evidence.observedAt)
        case let .collectionCompleted(round):
            return endCollection(round: round, at: evidence.observedAt)
        case let .finish(displayedTotal):
            return finish(event, displayedTotal: displayedTotal)
        case let .stop(reason):
            guard canEnd(at: evidence.observedAt) else { return .rejected(.staleObservation) }
            return transition(to: .stopped(reason), at: evidence.observedAt)
        }
    }

    private var isEnded: Bool {
        switch phase {
        case .finished, .stopped: return true
        default: return false
        }
    }

    private var allThrowsScored: Bool {
        records.count == Self.throwCount && records.values.allSatisfy { $0.score.points != nil }
    }

    private static func isValidTotal(_ value: Int) -> Bool {
        (0...(throwCount * 60)).contains(value)
    }

    private mutating func acceptThrow(
        _ event: Event, order: ThrowOrder, score: ObservedScore
    ) -> Disposition {
        guard case let .known(position) = order else {
            return recordUnmatched(event, .unknownThrowOrder)
        }
        guard position.isValid else { return recordUnmatched(event, .invalidThrowPosition) }
        let evidence = event.evidence
        let time = evidence.observedAt
        guard var window = windows[position.round], window.contains(time) else {
            return recordUnmatched(event, .outsideRoundWindow)
        }

        let incoming: ThrowScore
        switch score {
        case let .unknown(reason):
            incoming = .unknown(reason)
        case let .points(points):
            guard evidence.source == .scoringDisplay else {
                return recordUnmatched(event, .scoreFromNonScoringSource)
            }
            guard (0...60).contains(points) else { return recordUnmatched(event, .invalidScore) }
            incoming = .confirmed(ScoreEvidence(points: points, evidence: evidence))
        }

        let disposition: Disposition
        if var existing = records[position] {
            switch (existing.score, incoming) {
            case (.unknown, .confirmed), (.unknown(.notObserved), .unknown(.displayUnavailable)):
                existing.score = incoming
                records[position] = existing
                disposition = .accepted
            case let (.confirmed(first), .confirmed(second)) where first.points != second.points:
                existing.score = .conflicting(first: first, second: second)
                records[position] = existing
                disposition = recordUnmatched(event, .conflictingScores)
            default:
                return .unchanged
            }
        } else {
            records[position] = ThrowRecord(position: position, firstEvidence: evidence, score: incoming)
            if phase == .receivingThrows(round: position.round),
               position.throwInRound == Self.throwsPerRound {
                phase = .roundEnded(round: position.round)
            }
            disposition = .accepted
        }
        window.latestThrowAt = max(window.latestThrowAt ?? time, time)
        windows[position.round] = window
        latestThrowAt = max(latestThrowAt ?? time, time)
        return disposition
    }

    private mutating func updateDisplay(_ isVisible: Bool, evidence: Evidence) -> Disposition {
        guard evidence.source == .scoringDisplay else { return .rejected(.scoreFromNonScoringSource) }
        let time = evidence.observedAt
        guard let startedAt = windows[1]?.openedAt, time >= startedAt,
              lastDisplayAt.map({ time > $0 }) != false else {
            return .rejected(.staleObservation)
        }
        lastDisplayAt = time
        isScoreDisplayVisible = isVisible
        return .accepted
    }

    private mutating func beginCollection(round: Int, at time: UInt64) -> Disposition {
        guard phase == .receivingThrows(round: round) || phase == .roundEnded(round: round),
              var window = windows[round] else {
            return .rejected(.unexpectedTransition)
        }
        guard time > window.openedAt, window.latestThrowAt.map({ time > $0 }) != false else {
            return .rejected(.staleObservation)
        }
        window.closedAt = time
        windows[round] = window
        return transition(to: .collecting(round: round), at: time)
    }

    private mutating func endCollection(round: Int, at time: UInt64) -> Disposition {
        guard phase == .collecting(round: round), let closedAt = windows[round]?.closedAt else {
            return .rejected(.unexpectedTransition)
        }
        guard time > closedAt else { return .rejected(.staleObservation) }
        if round == Self.roundCount {
            return transition(to: .awaitingFinish, at: time)
        }
        let nextRound = round + 1
        windows[nextRound] = RoundWindow(openedAt: time)
        return transition(to: .receivingThrows(round: nextRound), at: time)
    }

    private func canEnd(at time: UInt64) -> Bool {
        lastTransitionAt.map { time >= $0 } != false && latestThrowAt.map { time >= $0 } != false
    }

    private mutating func finish(_ event: Event, displayedTotal: Int?) -> Disposition {
        guard canEnd(at: event.evidence.observedAt) else { return .rejected(.staleObservation) }
        if let displayedTotal {
            guard event.evidence.source == .scoringDisplay else {
                return .rejected(.scoreFromNonScoringSource)
            }
            guard Self.isValidTotal(displayedTotal) else { return .rejected(.invalidScore) }
        }
        reportedFinalTotal = displayedTotal
        let disposition = transition(to: .finished, at: event.evidence.observedAt)
        if let displayedTotal, allThrowsScored, knownPointsTotal != displayedTotal {
            return recordUnmatched(
                event, .finalTotalMismatch(expectedFromThrows: knownPointsTotal, displayed: displayedTotal)
            )
        }
        return disposition
    }

    private mutating func transition(to phase: Phase, at time: UInt64) -> Disposition {
        self.phase = phase
        lastTransitionAt = time
        return .accepted
    }

    private mutating func recordUnmatched(_ event: Event, _ reason: UnmatchedReason) -> Disposition {
        let entry = UnmatchedEvent(event: event, reason: reason)
        if !unmatchedEvents.contains(entry) {
            unmatchedEvents.append(entry)
        }
        return .unmatched(reason)
    }
}
