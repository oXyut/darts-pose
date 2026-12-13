import Foundation

@main enum CoachingEvidenceCoreSmoke {
    typealias Evidence = CoachingEvidence
    typealias Timing = CoachingPresentationTiming

    struct Failure: Error {
        let message: String
    }

    static let game = UUID()
    static let conditions = Evidence.Conditions(playerID: "synthetic-player", aimID: "bull", throwingArm: .right,
                                                 equipmentID: "synthetic-darts", captureCompatibilityID: "synthetic-setup")
    static let comparison = Evidence.Comparison(gameID: game, conditions: conditions,
                                                 frontElbowHeightBoundary: 0, sideElbowAngleDegrees: 80...100)
    static let low: ClosedRange<Double> = -0.2 ... -0.1
    static let high: ClosedRange<Double> = 0 ... 0.1
    static let either: ClosedRange<Double> = -0.1 ... 0

    static func record(_ landing: Evidence.Landing, height: ClosedRange<Double>? = low,
                       side: ClosedRange<Double>? = 80...100, gameID: UUID = game,
                       conditions: Evidence.Conditions = conditions) -> Evidence.Throw {
        Evidence.Throw(id: UUID(), gameID: gameID, conditions: conditions,
                       frontElbowHeight: height, sideElbowAngleDegrees: side, landing: landing)
    }

    static func measured(_ distance: Double, height: ClosedRange<Double>? = low,
                         side: ClosedRange<Double>? = 80...100, error: Double = 0) -> Evidence.Throw {
        record(.measured(centerDistanceMM: distance,
                         verifiedBoundsMM: max(0, distance - error)...(distance + error)),
               height: height, side: side)
    }

    static func three(_ distance: Double, height: ClosedRange<Double>? = low,
                      side: ClosedRange<Double>? = 80...100, error: Double = 0) -> [Evidence.Throw] {
        (0..<3).map { _ in measured(distance, height: height, side: side, error: error) }
    }

    static func evaluate(_ records: [Evidence.Throw]) throws -> Evidence.Result {
        try Evidence.evaluate(comparison, records: records)
    }

    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message: message) }
    }

    static func main() throws {
        try fixedGroupsAndScope()
        try jointSensitivity()
        try missingMeasurements()
        try malformedInput()
        try presentationTiming()
        print("PASS: coaching evidence and presentation timing (synthetic only)")
    }

    static func fixedGroupsAndScope() throws {
        let baseline = three(10, error: 2) + three(40, height: high, error: 2)
        let incompatible = [
            Evidence.Conditions(playerID: "other", aimID: "bull", throwingArm: .right,
                                equipmentID: "synthetic-darts", captureCompatibilityID: "synthetic-setup"),
            Evidence.Conditions(playerID: "synthetic-player", aimID: "triple-20", throwingArm: .right,
                                equipmentID: "synthetic-darts", captureCompatibilityID: "synthetic-setup"),
            Evidence.Conditions(playerID: "synthetic-player", aimID: "bull", throwingArm: .left,
                                equipmentID: "synthetic-darts", captureCompatibilityID: "synthetic-setup"),
            Evidence.Conditions(playerID: "synthetic-player", aimID: "bull", throwingArm: .right,
                                equipmentID: "other", captureCompatibilityID: "synthetic-setup"),
            Evidence.Conditions(playerID: "synthetic-player", aimID: "bull", throwingArm: .right,
                                equipmentID: "synthetic-darts", captureCompatibilityID: "other")
        ]
        let noBounds = Evidence.Landing.unmeasured(onBoardConfirmed: false, verifiedBoundsMM: nil)
        let excluded = incompatible.map { record(noBounds, conditions: $0) } +
            [record(noBounds, gameID: UUID()), record(noBounds, side: 101...110)]
        let result = try evaluate(baseline + excluded)
        try expect(result.decision == .provisionalTrial(.lowerElbow), "safe positive gap should favor lower elbow")
        try expect(result.observedDifferenceMM == 30 && result.sensitivityDifferenceMM == 26...34,
                   "B minus A sign and per-throw error bounds")
        try expect(result.lowerElbow.verifiedThrowIDs == Array(baseline.prefix(3).map(\.id)) &&
                   result.higherElbow.verifiedThrowIDs == Array(baseline.suffix(3).map(\.id)),
                   "only same-game, compatible and definite throws count")
        try expect(result.counts.throwsSeen == 7 && result.lowerElbow.counts.throwsSeen == 3 &&
                   result.unboundedCandidateThrowIDs.isEmpty, "separate cohort count from side condition")

        let higherWins = try evaluate(three(45) + three(20, height: high))
        try expect(higherWins.decision == .provisionalTrial(.higherElbow), "negative gap should favor higher elbow")
        for (a, b) in [(10.0, 20.0), (20.0, 10.0)] {
            let boundary = try evaluate(three(a) + three(b, height: high))
            try expect(boundary.decision == .withheld([.differenceMayBeTooSmall]), "exactly 10 mm must withhold")
        }
        let insufficient = try evaluate(Array(baseline.dropFirst()))
        try expect(insufficient.decision == .withheld([.insufficientVerifiedThrows]), "two confirmed throws never suffice")
        try expect(try evaluate([]).decision == .withheld([.insufficientVerifiedThrows]), "empty game is insufficient")
    }

    static func jointSensitivity() throws {
        let mixed = try evaluate(three(10) + three(20, height: high) +
                                 three(0, height: either) + three(30, height: either))
        try expect(mixed.observedDifferenceMM == 10 && mixed.sensitivityDifferenceMM == -10...20 &&
                   mixed.decision == .withheld([.differenceMayReverseOrVanish]),
                   "mixed allocations reverse the sign; assigning all ambiguous throws to one group misses it")
        try expect(mixed.lowerElbow.possibleAdditionalThrowCount == 6 &&
                   mixed.higherElbow.possibleAdditionalThrowCount == 6 &&
                   mixed.lowerElbow.verifiedThrowIDs.count == 3, "straddling front boundary is never definite")

        let sideAndDistance = try evaluate(three(10, error: 5) + three(40, height: high, error: 5) +
                                            three(40, side: 79...80, error: 5))
        try expect(sideAndDistance.observedDifferenceMM == 30 && sideAndDistance.sensitivityDifferenceMM == 5...40 &&
                   sideAndDistance.decision == .withheld([.differenceMayBeTooSmall]),
                   "side overlap and distance uncertainty jointly lower the gap to 5 mm")

        let bothViews = try evaluate(three(10) + three(40, height: high) +
                                     three(80, height: nil, side: nil))
        try expect(bothViews.lowerElbow.possibleAdditionalThrowCount == 3 &&
                   bothViews.higherElbow.possibleAdditionalThrowCount == 3 &&
                   bothViews.lowerElbow.verifiedThrowIDs.count == 3 &&
                   bothViews.decision == .withheld([.differenceMayReverseOrVanish]),
                   "missing views cannot count as definite or be dropped from sensitivity")
        let onlySideMissing = try evaluate(three(10) + three(40, height: high) + three(40, side: nil))
        try expect(onlySideMissing.sensitivityDifferenceMM == 15...30 &&
                   onlySideMissing.decision == .provisionalTrial(.lowerElbow),
                   "missing side view admits a bounded optional addition without counting it as definite")
    }

    static func missingMeasurements() throws {
        let baseline = three(10) + three(40, height: high)
        let miss = record(.confirmedOffBoardOrBounce)
        let misses = try evaluate(baseline + [miss])
        try expect(misses.decision == .provisionalTrial(.lowerElbow) && misses.counts.throwsSeen == 7 &&
                   misses.counts.distanceEligible == 6 && misses.lowerElbow.counts.offBoardOrBounceRate == 0.25 &&
                   misses.lowerElbow.counts.distanceMissingRate == 0,
                   "independent misses count for failure rate but never enter the distance denominator")
        let unknownDistance = record(.unmeasured(onBoardConfirmed: false, verifiedBoundsMM: nil))
        let unknownBoth = record(.unmeasured(onBoardConfirmed: false, verifiedBoundsMM: nil), height: nil, side: nil)
        let unverified = record(.measured(centerDistanceMM: 10, verifiedBoundsMM: nil))
        let unbounded = try evaluate(baseline + [miss, unknownDistance, unknownBoth, unverified])
        try expect(unbounded.unboundedCandidateThrowIDs == [unknownDistance.id, unknownBoth.id, unverified.id] &&
                   unbounded.observedDifferenceMM == 30 && unbounded.sensitivityDifferenceMM == nil &&
                   unbounded.decision == .withheld([.unboundedCandidateDistances]) &&
                   unbounded.lowerElbow.counts.distanceMissingRate == 0.2,
                   "unbounded distances block advice and measured values without verified error remain observable")

        let retained = (0..<3).map { _ in
            record(.unmeasured(onBoardConfirmed: true, verifiedBoundsMM: 40...50))
        }
        let uncertain = (0..<3).map { _ in
            record(.unmeasured(onBoardConfirmed: false, verifiedBoundsMM: 40...50))
        }
        let retainedResult = try evaluate(baseline + retained)
        let uncertainResult = try evaluate(baseline + uncertain)
        try expect(retainedResult.sensitivityDifferenceMM == 10...15 &&
                   uncertainResult.sensitivityDifferenceMM == 10...30 &&
                   retainedResult.lowerElbow.verifiedThrowIDs.count == 3 &&
                   retainedResult.decision == .withheld([.differenceMayBeTooSmall]),
                   "bounded retained darts are included and uncertain retention admits exclusion")
    }

    static func malformedInput() throws {
        let good = measured(10)
        do {
            _ = try evaluate([good, good])
            throw Failure(message: "a replayed throw changed the sample count")
        } catch Evidence.InputError.duplicateThrowID(let id) {
            try expect(id == good.id, "duplicate error identifies its record")
        }
        let inconsistent = record(.measured(centerDistanceMM: 10, verifiedBoundsMM: 11...20))
        do {
            _ = try evaluate([inconsistent])
            throw Failure(message: "an inconsistent measurement was silently accepted")
        } catch Evidence.InputError.invalidMeasurement(let id) {
            try expect(id == inconsistent.id, "input error identifies its record")
        }
    }

    static func presentationTiming() throws {
        let stance = Timing.NextThrow.stanceStart(3500...3550)
        func evaluateTiming(_ audio: Timing.AudioAttempt, next: Timing.NextThrow = .stanceStart(3500...3550),
                            screen: ClosedRange<Int64>? = 2900...3000) throws -> Timing.Result {
            try Timing.evaluate(impactMS: 1000...1050, screenMS: screen, audio: audio, nextThrow: next)
        }

        let delivered = try evaluateTiming(.audibleEnd(3400...3499))
        try expect(delivered.delivery == .screenAndAudioOnTime &&
                   delivered.screenDelayMS == 1850...2000 && delivered.audibleEndDelayMS == 2350...2499,
                   "latest screen delay of 2000 ms and audio strictly before earliest next stance")
        let noScreen = try evaluateTiming(.audibleEnd(3400...3499), screen: nil)
        try expect(noScreen.delivery == .unaccepted && noScreen.screen == .missing && noScreen.audio == .onTime,
                   "audible end alone does not satisfy screen and voice")
        let lateScreen = try evaluateTiming(.audibleEnd(3400...3499), screen: 2950...3001)
        try expect(lateScreen.delivery == .unaccepted && lateScreen.screen == .outsideWindow,
                   "screen uncertainty crossing deadline never qualifies")
        let earlyScreen = try evaluateTiming(.endUnknown, screen: 1040...1060)
        try expect(earlyScreen.delivery == .screenOnly && earlyScreen.screen == .outsideWindow,
                   "a potentially pre-impact screen is recorded without passing its deadline")

        let failures: [(Timing.AudioAttempt, Timing.NextThrow, Timing.AudioStatus)] = [
            (.audibleEnd(3400...3500), stance, .outsideWindow),
            (.audibleEnd(3501...3520), stance, .outsideWindow),
            (.endUnknown, stance, .endUnknown),
            (.skipped, stance, .skipped),
            (.interrupted, stance, .interrupted),
            (.audibleEnd(3400...3450), .stanceStartUnknown, .nextStanceStartUnknown),
            (.audibleEnd(3400...3450), .noneInGame, .noNextThrowInGame)
        ]
        for (attempt, next, reason) in failures {
            let result = try evaluateTiming(attempt, next: next)
            try expect(result.delivery == .screenOnly && result.audio == reason,
                       "screen-only delivery must preserve its audio reason")
        }
    }
}
