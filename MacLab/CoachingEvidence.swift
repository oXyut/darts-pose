import Foundation

/// Provisional comparison of observed bull-center distances under matching conditions.
enum CoachingEvidence {
    static let minimumVerifiedThrowsPerGroup = 3
    static let minimumUsefulDifferenceMM = 10.0

    enum Group: String, Codable, Equatable {
        case lowerElbow, higherElbow
    }

    struct Conditions: Codable, Equatable {
        enum Arm: String, Codable, Equatable { case left, right }

        let playerID: String
        let aimID: String
        let throwingArm: Arm
        let equipmentID: String
        let captureCompatibilityID: String
    }

    struct Comparison {
        let gameID: UUID
        let conditions: Conditions
        /// Fixed before observing landings. A is strictly below the boundary; B includes it.
        let frontElbowHeightBoundary: Double
        /// Inclusive range of side-view projected angles, fixed before observing landings.
        let sideElbowAngleDegrees: ClosedRange<Double>
    }

    enum Landing: Codable, Equatable {
        case measured(centerDistanceMM: Double, verifiedBoundsMM: ClosedRange<Double>?)
        case unmeasured(onBoardConfirmed: Bool, verifiedBoundsMM: ClosedRange<Double>?)
        case confirmedOffBoardOrBounce
    }

    struct Throw: Codable, Equatable {
        let id: UUID
        let gameID: UUID
        let conditions: Conditions
        /// Nil when the corresponding view does not provide a usable feature interval.
        let frontElbowHeight: ClosedRange<Double>?
        let sideElbowAngleDegrees: ClosedRange<Double>?
        let landing: Landing
    }

    enum InputError: Error, Equatable {
        case invalidComparison
        case duplicateThrowID(UUID)
        case invalidMeasurement(UUID)
    }

    struct Counts: Codable, Equatable {
        fileprivate(set) var throwsSeen = 0
        fileprivate(set) var confirmedOffBoardOrBounce = 0
        fileprivate(set) var unmeasured = 0

        var distanceEligible: Int { throwsSeen - confirmedOffBoardOrBounce }

        var offBoardOrBounceRate: Double? {
            guard throwsSeen > 0 else { return nil }
            return Double(confirmedOffBoardOrBounce) / Double(throwsSeen)
        }

        var distanceMissingRate: Double? {
            guard distanceEligible > 0 else { return nil }
            return Double(unmeasured) / Double(distanceEligible)
        }

        fileprivate mutating func record(_ landing: Landing) {
            throwsSeen += 1
            switch landing {
            case .confirmedOffBoardOrBounce: confirmedOffBoardOrBounce += 1
            case .unmeasured: unmeasured += 1
            case .measured: break
            }
        }
    }

    struct GroupSummary: Codable, Equatable {
        /// Includes misses and unmeasured throws whose side condition and front group are definite.
        let counts: Counts
        let observedDistanceCount: Int
        let observedMedianMM: Double?
        /// The observed throws with verified bounds that count toward the minimum sample size.
        let verifiedThrowIDs: [UUID]
        /// A throw can be a possible addition to both groups. These counts cannot be summed.
        let possibleAdditionalThrowCount: Int
    }

    enum WithholdingReason: String, Codable, Equatable {
        case insufficientVerifiedThrows
        case unboundedCandidateDistances
        case differenceMayReverseOrVanish
        case differenceMayBeTooSmall
    }

    enum Decision: Codable, Equatable {
        /// The observed association supports trying this elbow-height group.
        case provisionalTrial(Group)
        case withheld([WithholdingReason])
    }

    struct Result: Codable, Equatable {
        let counts: Counts
        let lowerElbow: GroupSummary
        let higherElbow: GroupSummary
        let observedDifferenceMM: Double?
        /// Conservative outer bounds of B minus A, jointly accounting for measurement and membership.
        let sensitivityDifferenceMM: ClosedRange<Double>?
        let unboundedCandidateThrowIDs: [UUID]
        let decision: Decision
    }

    /// Pass one canonical record per throw. Only the current game and explicitly eligible prior games are used.
    /// The caller supplies independently verified bounds; calibration targets are insufficient.
    static func evaluate(_ comparison: Comparison, records: [Throw],
                         priorGameIDs: Set<UUID> = []) throws -> Result {
        let ids = [comparison.conditions.playerID, comparison.conditions.aimID,
                   comparison.conditions.equipmentID, comparison.conditions.captureCompatibilityID]
        guard ids.allSatisfy({ !$0.isEmpty }),
              comparison.frontElbowHeightBoundary.isFinite,
              validAngle(comparison.sideElbowAngleDegrees) else {
            throw InputError.invalidComparison
        }

        var counts = Counts()
        var lower = GroupEvidence()
        var higher = GroupEvidence()
        var seen = Set<UUID>()
        var unbounded: [UUID] = []

        for record in records where (record.gameID == comparison.gameID || priorGameIDs.contains(record.gameID))
            && record.conditions == comparison.conditions {
            guard seen.insert(record.id).inserted else { throw InputError.duplicateThrowID(record.id) }
            guard record.frontElbowHeight.map(finite) ?? true,
                  record.sideElbowAngleDegrees.map(validAngle) ?? true,
                  validDistance(record.landing) else {
                throw InputError.invalidMeasurement(record.id)
            }
            counts.record(record.landing)

            let sideAngle = record.sideElbowAngleDegrees
            let sideCondition = comparison.sideElbowAngleDegrees
            if let sideAngle, !sideAngle.overlaps(sideCondition) { continue }
            let sideConfirmed = sideAngle.map {
                sideCondition.contains($0.lowerBound) && sideCondition.contains($0.upperBound)
            } ?? false

            let boundary = comparison.frontElbowHeightBoundary
            let canBeLower = record.frontElbowHeight.map { $0.lowerBound < boundary } ?? true
            let canBeHigher = record.frontElbowHeight.map { $0.upperBound >= boundary } ?? true
            let definiteLower = sideConfirmed && !canBeHigher
            let definiteHigher = sideConfirmed && !canBeLower
            if definiteLower { lower.counts.record(record.landing) }
            if definiteHigher { higher.counts.record(record.landing) }

            let distance: Double?
            let bounds: ClosedRange<Double>?
            let onBoardConfirmed: Bool
            switch record.landing {
            case let .measured(value, verifiedBounds):
                distance = value
                bounds = verifiedBounds
                onBoardConfirmed = true
            case let .unmeasured(confirmed, verifiedBounds):
                distance = nil
                bounds = verifiedBounds
                onBoardConfirmed = confirmed
            case .confirmedOffBoardOrBounce:
                continue
            }

            if bounds == nil { unbounded.append(record.id) }
            if canBeLower {
                lower.add(record.id, distance: distance, bounds: bounds,
                          required: definiteLower && onBoardConfirmed)
            }
            if canBeHigher {
                higher.add(record.id, distance: distance, bounds: bounds,
                           required: definiteHigher && onBoardConfirmed)
            }
        }

        let lowerSummary = lower.summary
        let higherSummary = higher.summary
        let observedDifference: Double?
        if let a = lowerSummary.observedMedianMM, let b = higherSummary.observedMedianMM {
            observedDifference = b - a
        } else {
            observedDifference = nil
        }

        var reasons: [WithholdingReason] = []
        if min(lowerSummary.verifiedThrowIDs.count, higherSummary.verifiedThrowIDs.count) < minimumVerifiedThrowsPerGroup {
            reasons.append(.insufficientVerifiedThrows)
        }

        let sensitivity: ClosedRange<Double>?
        if !unbounded.isEmpty {
            sensitivity = nil
            reasons.append(.unboundedCandidateDistances)
        } else if let a = lower.medianBounds(), let b = higher.medianBounds() {
            sensitivity = (b.lowerBound - a.upperBound)...(b.upperBound - a.lowerBound)
        } else {
            sensitivity = nil
        }

        if let sensitivity,
           sensitivity.lowerBound <= minimumUsefulDifferenceMM,
           sensitivity.upperBound >= -minimumUsefulDifferenceMM {
            reasons.append(sensitivity.contains(0) ? .differenceMayReverseOrVanish : .differenceMayBeTooSmall)
        }

        let decision: Decision
        if let sensitivity, reasons.isEmpty {
            decision = .provisionalTrial(sensitivity.lowerBound > 0 ? .lowerElbow : .higherElbow)
        } else {
            decision = .withheld(reasons)
        }
        return Result(counts: counts, lowerElbow: lowerSummary, higherElbow: higherSummary,
                      observedDifferenceMM: observedDifference, sensitivityDifferenceMM: sensitivity,
                      unboundedCandidateThrowIDs: unbounded, decision: decision)
    }

    private struct GroupEvidence {
        var counts = Counts()
        var observedDistances: [Double] = []
        var verifiedThrowIDs: [UUID] = []
        var requiredBounds: [ClosedRange<Double>] = []
        var optionalBounds: [ClosedRange<Double>] = []
        var optionalThrowCount = 0

        mutating func add(_ id: UUID, distance: Double?, bounds: ClosedRange<Double>?, required: Bool) {
            if required {
                if let distance { observedDistances.append(distance) }
                if let bounds {
                    requiredBounds.append(bounds)
                    if distance != nil { verifiedThrowIDs.append(id) }
                }
            } else {
                optionalThrowCount += 1
                if let bounds { optionalBounds.append(bounds) }
            }
        }

        var summary: GroupSummary {
            GroupSummary(counts: counts, observedDistanceCount: observedDistances.count,
                         observedMedianMM: median(observedDistances), verifiedThrowIDs: verifiedThrowIDs,
                         possibleAdditionalThrowCount: optionalThrowCount)
        }

        func medianBounds() -> ClosedRange<Double>? {
            guard !requiredBounds.isEmpty else { return nil }
            let lowers = requiredBounds.map(\.lowerBound)
            let uppers = requiredBounds.map(\.upperBound)
            let optionalLowers = optionalBounds.map(\.lowerBound).sorted()
            let optionalUppers = optionalBounds.map(\.upperBound).sorted(by: >)
            var lower = Double.infinity
            var upper = -Double.infinity
            // For each count, the smallest lower endpoints and largest upper endpoints
            // give the extreme medians. Independent group bounds allow mixed allocations.
            for count in 0...optionalBounds.count {
                if let low = median(lowers + optionalLowers.prefix(count)),
                   let high = median(uppers + optionalUppers.prefix(count)) {
                    lower = min(lower, low)
                    upper = max(upper, high)
                }
            }
            return lower...upper
        }
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let right = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            let left = sorted[right - 1]
            return left + (sorted[right] - left) / 2
        }
        return sorted[right]
    }

    private static func finite(_ range: ClosedRange<Double>) -> Bool {
        range.lowerBound.isFinite && range.upperBound.isFinite && range.lowerBound <= range.upperBound
    }

    private static func validAngle(_ range: ClosedRange<Double>) -> Bool {
        finite(range) && range.lowerBound >= 0 && range.upperBound <= 180
    }

    private static func validDistance(_ landing: Landing) -> Bool {
        switch landing {
        case let .measured(value, bounds):
            return value.isFinite && value >= 0 && (bounds.map { validDistanceBounds($0) && $0.contains(value) } ?? true)
        case let .unmeasured(_, bounds):
            return bounds.map(validDistanceBounds) ?? true
        case .confirmedOffBoardOrBounce:
            return true
        }
    }

    private static func validDistanceBounds(_ range: ClosedRange<Double>) -> Bool {
        finite(range) && range.lowerBound >= 0
    }
}

/// Evaluates evidence from the original presentation attempt on one synchronized clock.
enum CoachingPresentationTiming {
    static let screenDeadlineMS: Int64 = 2_000

    enum AudioAttempt {
        /// Independently observed end of the original audible prompt, including synchronization uncertainty.
        case audibleEnd(ClosedRange<Int64>)
        case endUnknown
        case interrupted
        case skipped
    }

    enum NextThrow {
        case stanceStart(ClosedRange<Int64>)
        case stanceStartUnknown
        case noneInGame
    }

    enum ScreenStatus: String, Codable, Equatable {
        case missing
        case onTime
        case outsideWindow
    }

    enum AudioStatus: String, Codable, Equatable {
        case onTime
        case interrupted
        case skipped
        case endUnknown
        case nextStanceStartUnknown
        case noNextThrowInGame
        case outsideWindow
    }

    enum Delivery: String, Codable, Equatable {
        case screenAndAudioOnTime
        case screenOnly
        case unaccepted
    }

    enum InputError: Error {
        case invalidTimestamp
    }

    struct Result: Codable, Equatable {
        let screen: ScreenStatus
        let audio: AudioStatus
        let delivery: Delivery
        let screenDelayMS: ClosedRange<Int64>?
        let audibleEndDelayMS: ClosedRange<Int64>?
    }

    static func evaluate(impactMS: ClosedRange<Int64>, screenMS: ClosedRange<Int64>?,
                         audio: AudioAttempt, nextThrow: NextThrow) throws -> Result {
        var timestamps = [impactMS]
        if let screenMS { timestamps.append(screenMS) }
        if case let .audibleEnd(end) = audio { timestamps.append(end) }
        if case let .stanceStart(start) = nextThrow { timestamps.append(start) }
        guard timestamps.allSatisfy({ $0.lowerBound >= 0 && $0.lowerBound <= $0.upperBound }) else {
            throw InputError.invalidTimestamp
        }

        let screenDelay = screenMS.map { delay($0, after: impactMS) }
        let screen: ScreenStatus
        if let screenDelay {
            screen = screenDelay.lowerBound >= 0 && screenDelay.upperBound <= screenDeadlineMS ? .onTime : .outsideWindow
        } else {
            screen = .missing
        }

        let audibleEndDelay: ClosedRange<Int64>?
        if case let .audibleEnd(end) = audio {
            audibleEndDelay = delay(end, after: impactMS)
        } else {
            audibleEndDelay = nil
        }

        let audioStatus: AudioStatus
        switch (audio, nextThrow) {
        case (_, .noneInGame): audioStatus = .noNextThrowInGame
        case (.interrupted, _): audioStatus = .interrupted
        case (.skipped, _): audioStatus = .skipped
        case (.endUnknown, _): audioStatus = .endUnknown
        case (.audibleEnd, .stanceStartUnknown): audioStatus = .nextStanceStartUnknown
        case let (.audibleEnd(end), .stanceStart(start)):
            audioStatus = end.lowerBound >= impactMS.upperBound && end.upperBound < start.lowerBound ? .onTime : .outsideWindow
        }

        let delivery: Delivery
        if screen == .onTime && audioStatus == .onTime {
            delivery = .screenAndAudioOnTime
        } else if screen != .missing && audioStatus != .onTime {
            delivery = .screenOnly
        } else {
            delivery = .unaccepted
        }
        return Result(screen: screen, audio: audioStatus, delivery: delivery,
                      screenDelayMS: screenDelay, audibleEndDelayMS: audibleEndDelay)
    }

    private static func delay(_ event: ClosedRange<Int64>, after impact: ClosedRange<Int64>) -> ClosedRange<Int64> {
        (event.lowerBound - impact.upperBound)...(event.upperBound - impact.lowerBound)
    }
}
