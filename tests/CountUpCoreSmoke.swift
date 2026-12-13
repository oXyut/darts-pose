@main
enum CountUpCoreSmoke {
    private typealias Core = CountUpCore

    static func main() {
        scoreOrderIsExplicit()
        distinguishesMissingScoreAndZero()
        leavesAggregateAndUnknownOrderUnmatched()
        handlesCollectionAndDelayedEvidence()
        detectsDuplicateAndConflictingEvidence()
        checksSourceAndGameBoundaries()
        finishesEightRoundsAndChecksTheTotal()
        preservesPartialGames()
        print("CountUpCore: 8 scenarios passed")
    }

    private static func event(
        _ id: String, _ time: UInt64, _ input: Core.Input,
        source: Core.Source = .scoringDisplay, gameID: String = "synthetic"
    ) -> Core.Event {
        .init(gameID: gameID, evidence: .init(eventID: id, source: source, observedAt: time), input: input)
    }

    private static func dart(
        _ id: String, _ time: UInt64, round: Int = 1, index: Int,
        _ score: Core.ObservedScore, source: Core.Source = .scoringDisplay
    ) -> Core.Event {
        event(id, time, .throwObserved(order: .known(.init(round: round, throwInRound: index)), score: score),
              source: source)
    }

    private static func send(
        _ core: inout Core, _ event: Core.Event, _ expected: Core.Disposition = .accepted,
        line: UInt = #line
    ) {
        let actual = core.accept(event)
        precondition(actual == expected, "Line \(line), \(event.evidence.eventID): \(actual), expected \(expected)")
    }

    private static func startedGame() -> Core {
        var core = Core(gameID: "synthetic")
        send(&core, event("start", 10, .start))
        precondition(core.phase == .receivingThrows(round: 1))
        return core
    }

    private static func scoreOrderIsExplicit() {
        for expected in [[0, 20], [20, 0], [20, 20], [0, 0]] {
            var core = startedGame()
            // Both normalized scores can be observed in one display update.
            send(&core, dart("second", 20, index: 2, .points(expected[1])))
            precondition(core.throwsInOrder.map { $0.position.throwInRound } == [2])
            send(&core, dart("first", 20, index: 1, .points(expected[0])))
            precondition(core.throwsInOrder.map { $0.position.throwInGame } == [1, 2])
            precondition(core.throwsInOrder.compactMap { $0.score.points } == expected)
            precondition(core.knownPointsTotal == expected.reduce(0, +))
            precondition(core.unfilledThrowSlots == 22)
        }
    }

    private static func distinguishesMissingScoreAndZero() {
        var core = startedGame()
        send(&core, event("visible", 11, .scoreDisplayAvailability(isVisible: true)))
        send(&core, dart("off-board", 12, index: 1, .unknown(.notObserved), source: .throwDetection))
        send(&core, event("lost-display", 13, .scoreDisplayAvailability(isVisible: false)))
        send(&core, dart("second-missing", 14, index: 2, .unknown(.displayUnavailable), source: .throwDetection))
        precondition(core.isScoreDisplayVisible == false)
        precondition(core.throwsInOrder.map { $0.score } == [.unknown(.notObserved), .unknown(.displayUnavailable)])
        send(&core, event("old-visible", 12, .scoreDisplayAvailability(isVisible: true)), .rejected(.staleObservation))
        precondition(core.isScoreDisplayVisible == false)

        send(&core, event("visible-again", 15, .scoreDisplayAvailability(isVisible: true)))
        send(&core, dart("explicit-zero", 16, index: 1, .points(0)))
        send(&core, dart("third", 17, index: 3, .points(20)))
        precondition(core.isScoreDisplayVisible == true)
        precondition(core.phase == .roundEnded(round: 1))
        precondition(core.throwsInOrder.map { $0.score.points } == [0, nil, 20])
        precondition(core.throwsInOrder[0].firstEvidence.eventID == "off-board")
        precondition(core.throwsInOrder[1].score == .unknown(.displayUnavailable))
        if case let .confirmed(score) = core.throwsInOrder[0].score {
            precondition(score.evidence.eventID == "explicit-zero")
        } else {
            preconditionFailure("Expected a scoring display observation")
        }
    }

    private static func leavesAggregateAndUnknownOrderUnmatched() {
        var core = startedGame()
        send(&core, dart("known-first", 11, index: 1, .unknown(.notObserved), source: .throwDetection))
        send(&core, dart("known-second", 12, index: 2, .unknown(.notObserved), source: .throwDetection))
        let aggregate = event("two-throws-total", 13, .aggregateOnly(round: 1, displayedTotal: 20))
        send(&core, aggregate, .unmatched(.aggregateOnly))
        send(&core, aggregate, .duplicate)
        let unknown = event("unplaced", 14, .throwObserved(order: .unknown(round: 1), score: .points(20)))
        send(&core, unknown, .unmatched(.unknownThrowOrder))
        send(&core, event("finish", 15, .finish(displayedTotal: 20)))
        precondition(core.throwsInOrder.map { $0.position.throwInRound } == [1, 2])
        precondition(core.throwsInOrder.allSatisfy { $0.score.points == nil })
        precondition(core.reportedFinalTotal == 20 && core.reconciledTotal == nil)
        precondition(core.unmatchedEvents.map { $0.event } == [aggregate, unknown])
    }

    private static func handlesCollectionAndDelayedEvidence() {
        var core = startedGame()
        send(&core, dart("detected", 15, index: 1, .unknown(.notObserved), source: .throwDetection))
        send(&core, dart("third-before-second", 17, index: 3, .unknown(.notObserved), source: .throwDetection))
        precondition(core.phase == .roundEnded(round: 1))
        precondition(core.throwsInOrder.map { $0.position.throwInRound } == [1, 3])
        send(&core, event("invalid-early-collection", 17, .collectionStarted(round: 1)), .rejected(.staleObservation))
        send(&core, event("collection", 20, .collectionStarted(round: 1)))
        precondition(core.phase == .collecting(round: 1))
        send(&core, dart("pickup", 20, index: 2, .unknown(.notObserved), source: .throwDetection),
             .unmatched(.outsideRoundWindow))
        send(&core, event("wrong-round", 25, .collectionCompleted(round: 2)), .rejected(.unexpectedTransition))
        send(&core, event("collected", 30, .collectionCompleted(round: 1)))
        precondition(core.phase == .receivingThrows(round: 2))
        send(&core, dart("round-two", 30, round: 2, index: 1, .points(20)))
        send(&core, dart("late-first", 18, index: 1, .points(0)))
        send(&core, dart("late-third", 19, index: 3, .points(20)))
        send(&core, dart("stale-display", 29, index: 2, .points(20)), .unmatched(.outsideRoundWindow))
        send(&core, dart("before-round-two", 29, round: 2, index: 2, .points(20)),
             .unmatched(.outsideRoundWindow))
        send(&core, event("stale-finish", 29, .finish(displayedTotal: nil)), .rejected(.staleObservation))
        precondition(core.throwsInOrder.map { $0.position.throwInGame } == [1, 3, 4])
        precondition(core.throwsInOrder.map { $0.score.points } == [0, 20, 20])
        precondition(core.phase == .receivingThrows(round: 2))
    }

    private static func detectsDuplicateAndConflictingEvidence() {
        var core = startedGame()
        let original = dart("first", 11, index: 1, .points(20))
        send(&core, original)
        send(&core, original, .duplicate)
        send(&core, dart("repeat-observation", 12, index: 1, .points(20)), .unchanged)
        let conflicting = dart("conflict", 13, index: 1, .points(0))
        send(&core, conflicting, .unmatched(.conflictingScores))
        send(&core, conflicting, .duplicate)
        let altered = dart("first", 11, index: 2, .points(20))
        send(&core, altered, .unmatched(.conflictingEventID))
        send(&core, altered, .unmatched(.conflictingEventID))
        precondition(core.throwsInOrder.count == 1 && core.knownPointsTotal == 0)
        precondition(core.throwsInOrder[0].score == .conflicting(
            first: .init(points: 20, evidence: original.evidence),
            second: .init(points: 0, evidence: conflicting.evidence)
        ))
        precondition(core.unmatchedEvents.map { $0.reason } == [.conflictingScores, .conflictingEventID])
    }

    private static func checksSourceAndGameBoundaries() {
        var core = Core(gameID: "synthetic")
        let early = dart("pre-start-arrival", 11, index: 1, .points(20))
        send(&core, early, .rejected(.gameNotStarted))
        send(&core, event("start", 10, .start, gameID: "another"), .rejected(.differentGame))
        precondition(core.phase == .waitingForStart)
        send(&core, event("start", 10, .start))
        send(&core, early)
        send(&core, dart("detector-score", 12, index: 2, .points(0), source: .throwDetection),
             .unmatched(.scoreFromNonScoringSource))
        send(&core, dart("invalid-score", 13, index: 2, .points(-1)), .unmatched(.invalidScore))
        send(&core, dart("invalid-round", 14, round: 9, index: 1, .points(20)), .unmatched(.invalidThrowPosition))
        send(&core, dart("invalid-index", 14, index: 4, .points(20)), .unmatched(.invalidThrowPosition))
        send(&core, dart("future-round", 14, round: 2, index: 1, .points(20)), .unmatched(.outsideRoundWindow))
        send(&core, event("old-aggregate", 9, .aggregateOnly(round: nil, displayedTotal: 20)),
             .rejected(.staleObservation))
        send(&core, event("not-a-display-total", 20, .finish(displayedTotal: 20), source: .gameControl),
             .rejected(.scoreFromNonScoringSource))
        precondition(core.throwsInOrder.count == 1 && core.knownPointsTotal == 20)
    }

    private static func finishesEightRoundsAndChecksTheTotal() {
        var core = startedGame()
        var time: UInt64 = 10
        for round in 1...8 {
            for (offset, score) in [0, 20, 20].enumerated() {
                time += 1
                send(&core, dart("round-\(round)-dart-\(offset)", time, round: round, index: offset + 1, .points(score)))
            }
            precondition(core.phase == .roundEnded(round: round))
            if round < 8 {
                send(&core, event("collect-\(round)", time + 1, .collectionStarted(round: round)))
                send(&core, event("collected-\(round)", time + 2, .collectionCompleted(round: round)))
                time += 2
                precondition(core.phase == .receivingThrows(round: round + 1))
            }
        }
        precondition(core.reconciledTotal == nil)
        precondition(core.knownPointsTotal == 320 && core.unfilledThrowSlots == 0)
        precondition(core.throwsInOrder.map { $0.position.throwInGame } == Array(1...24).map(Optional.some))

        var withLastCollection = core
        send(&withLastCollection, event("collect-8", time + 1, .collectionStarted(round: 8)))
        send(&withLastCollection, event("collected-8", time + 2, .collectionCompleted(round: 8)))
        precondition(withLastCollection.phase == .awaitingFinish)
        send(&withLastCollection, event("finish", time + 3, .finish(displayedTotal: nil)))
        precondition(withLastCollection.reconciledTotal == 320)

        var mismatch = core
        send(&mismatch, event("finish", time, .finish(displayedTotal: 300)),
             .unmatched(.finalTotalMismatch(expectedFromThrows: 320, displayed: 300)))
        precondition(mismatch.phase == .finished && mismatch.reconciledTotal == nil)
        precondition(mismatch.reportedFinalTotal == 300)

        let finish = event("finish", time, .finish(displayedTotal: 320))
        var ambiguous = core
        send(&ambiguous, event("extra-unplaced", time,
                               .throwObserved(order: .unknown(round: nil), score: .points(0))),
             .unmatched(.unknownThrowOrder))
        send(&ambiguous, finish)
        precondition(ambiguous.knownPointsTotal == 320 && ambiguous.reconciledTotal == nil)

        send(&core, finish)
        send(&core, finish, .duplicate)
        send(&core, dart("after-finish", time - 1, round: 8, index: 1, .points(60)), .rejected(.gameEnded))
        precondition(core.phase == .finished && core.reconciledTotal == 320)
        precondition(core.reportedFinalTotal == 320 && core.unmatchedEvents.isEmpty)
    }

    private static func preservesPartialGames() {
        var core = startedGame()
        send(&core, dart("first", 11, index: 1, .points(0)))
        send(&core, dart("second-missing", 12, index: 2, .unknown(.notObserved), source: .throwDetection))
        send(&core, event("stale-stop", 11, .stop(.recordingLimit), source: .gameControl), .rejected(.staleObservation))
        send(&core, event("stop", 12, .stop(.disconnected), source: .gameControl))
        send(&core, event("finish", 13, .finish(displayedTotal: 0)), .rejected(.gameEnded))
        send(&core, dart("delayed-score", 12, index: 2, .points(20)), .rejected(.gameEnded))
        precondition(core.phase == .stopped(.disconnected))
        precondition(core.throwsInOrder.map { $0.score.points } == [0, nil])
        precondition(core.unfilledThrowSlots == 22 && core.reconciledTotal == nil)

        var earlyFinish = startedGame()
        send(&earlyFinish, dart("first", 11, index: 1, .points(0)))
        send(&earlyFinish, event("finish", 12, .finish(displayedTotal: 0)))
        precondition(earlyFinish.phase == .finished && earlyFinish.reconciledTotal == nil)
        precondition(earlyFinish.unfilledThrowSlots == 23)
    }
}
