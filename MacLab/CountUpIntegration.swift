import Foundation

/// Intake for normalized observations. All event times share the Mac monotonic clock.
/// Scoring uses nanoseconds, matching uses microseconds, and pose sampling uses seconds.
struct CountUpIntegration {
    typealias Matcher = ThrowEventMatcher
    typealias Pose = TwoViewPoseFeatures
    typealias Board = BoardDistanceValidation

    struct Configuration: Codable, Equatable {
        let conditions: CoachingEvidence.Conditions
        let algorithmRevision: String
        let frontBoundary: Double
        let sideAngleDegrees: ClosedRange<Double>
    }

    struct Readiness {
        let calibratedBoard: Bool
        let frontAndSidePoseReady: Bool
        let synchronizedSources: Bool
        let independentlyReadableThrowScores: Bool
        let storageReady: Bool

        var canStart: Bool {
            calibratedBoard && frontAndSidePoseReady && synchronizedSources
                && independentlyReadableThrowScores && storageReady
        }
    }

    /// The display adapter supplies an independently identified position for each individual score.
    enum DisplayRead {
        case started
        case individual(position: CountUpCore.Position, points: Int)
        case totalOnly(round: Int?, points: Int)
        case visibility(Bool)
        case finished(total: Int?)

        var input: CountUpCore.Input {
            switch self {
            case .started: return .start
            case let .individual(position, points): return .throwObserved(order: .known(position), score: .points(points))
            case let .totalOnly(round, points): return .aggregateOnly(round: round, displayedTotal: points)
            case .visibility(let visible): return .scoreDisplayAvailability(isVisible: visible)
            case .finished(let total): return .finish(displayedTotal: total)
            }
        }
    }

    struct IndexedSlot {
        let position: CountUpCore.Position
        let candidate: Matcher.Slot
    }

    struct BoardInput {
        let evidence: Board.Evidence
        let calibration: Board.ValidatedCalibration?
        let state: Board.CalibrationState
    }

    struct PoseInput {
        let view: Pose.ViewInput
        /// Independent geometry/estimation error in arm-length units or degrees.
        let featureError: Double?
        /// Additional uncertainty of pose capture relative to the matched release.
        let relativeClockErrorSeconds: Double
    }

    struct Snapshot {
        let scope: Matcher.Scope
        let connections: [Matcher.Source: Matcher.Connection]
        let slots: [IndexedSlot]
        let observations: [Matcher.Observation]
        let board: [UUID: BoardInput]
        let pose: [UUID: PoseInput]
        let receiptCutoff: Matcher.Tick
        let decisionTime: Matcher.Tick
    }

    enum MatchStatus: String, Codable {
        case matched, pending, missing, ambiguous, expired, blocked

        init(_ decision: Matcher.Decision) {
            switch decision {
            case .matched: self = .matched
            case .pending: self = .pending
            case .missing: self = .missing
            case .ambiguous: self = .ambiguous
            case .expired: self = .expired
            case .blocked: self = .blocked
            }
        }
    }

    struct Feature: Codable, Equatable {
        let value: Double
        let verifiedBounds: ClosedRange<Double>?
        let validSamples: Int
        let expectedSamples: Int
    }

    enum DistanceMissing: Codable, Equatable {
        case unmatchedImpact, noBoardEvidence, zoneOnly
        case board(Board.MissingReason)
    }

    struct Measurement: Codable, Equatable {
        let position: CountUpCore.Position
        let evidence: CoachingEvidence.Throw
        let distance: Board.Measurement?
        let distanceMissing: DistanceMissing?
        let front: Feature?
        let side: Feature?
        let decisionUS: Matcher.Tick
        let impactUS: Matcher.Interval?
        let releaseUS: Matcher.Interval?
        let impact: MatchStatus
        let release: MatchStatus
        let frontMatch: MatchStatus
        let sideMatch: MatchStatus
        let candidateIDs: [UUID]

        var complete: Bool { impactUS != nil && releaseUS != nil && front != nil && side != nil && distance != nil }
    }

    struct Advice: Codable, Equatable {
        let contentID: String
        let throwID: UUID
        let group: CoachingEvidence.Group
        let statistics: CoachingEvidence.Result
        let priorGameIDs: [UUID]

        var trial: String {
            group == .higherElbow ? "次は、構えで普段の高めの肘の位置を試してください。"
                : "次は、構えで普段の低めの肘の位置を試してください。"
        }

        var audioText: String { trial }

        var screenText: String {
            let low = statistics.lowerElbow.verifiedThrowIDs.count
            let high = statistics.higherElbow.verifiedThrowIDs.count
            guard let difference = statistics.observedDifferenceMM,
                  let range = statistics.sensitivityDifferenceMM else { return trial }
            let summary = String(format: "中央値の差（高め − 低め）%.1f mm、測定誤差と群の不確かさを含む範囲 %.1f〜%.1f mm。",
                                 difference, range.lowerBound, range.upperBound)
            return "側面の肘角度が指定範囲内の投球を比較しました。確定投は低め \(low) 投、高め \(high) 投。"
                + summary + "観察に基づく暫定の提案です。" + trial
        }
    }

    struct Assessment {
        let statistics: CoachingEvidence.Result
        let advice: Advice?
        let priorThrowCount: Int
    }

    enum Failure: Error {
        case notReady, invalidSnapshot, invalidConfiguration, notFinished, conflictingMeasurement
    }

    let gameID: UUID
    let recordingID: UUID
    let configuration: Configuration
    let policy: Matcher.Policy
    private(set) var score: CountUpCore
    private(set) var events: [CountUpCore.Event] = []
    private(set) var measurements: [CountUpCore.Position: Measurement] = [:]
    private var throwIDs: [CountUpCore.Position: UUID] = [:]
    private var candidateOwners: [UUID: UUID] = [:]

    init(gameID: UUID, recordingID: UUID, configuration: Configuration,
         flightTimeUS: Matcher.Interval, readiness: Readiness) throws {
        guard readiness.canStart else { throw Failure.notReady }
        guard !configuration.algorithmRevision.isEmpty,
              let policy = Matcher.Policy(flightTime: flightTimeUS, poseOffsets: -300_000 ... -50_000) else {
            throw Failure.invalidConfiguration
        }
        self.gameID = gameID
        self.recordingID = recordingID
        self.configuration = configuration
        self.policy = policy
        score = CountUpCore(gameID: gameID.uuidString)
        _ = try CoachingEvidence.evaluate(comparison, records: [])
    }

    /// Total-only reads stay unmatched. Explicit individual zero is a confirmed score.
    @discardableResult
    mutating func acceptDisplay(_ read: DisplayRead, eventID: String, observedAtUS: Matcher.Tick) -> CountUpCore.Disposition {
        let (nanoseconds, overflow) = UInt64(max(0, observedAtUS)).multipliedReportingOverflow(by: 1_000)
        guard observedAtUS >= 0, !overflow else { return .rejected(.staleObservation) }
        return accept(.init(gameID: gameID.uuidString, evidence: .init(eventID: eventID, source: .scoringDisplay,
            observedAt: nanoseconds), input: read.input))
    }

    @discardableResult
    mutating func accept(_ event: CountUpCore.Event) -> CountUpCore.Disposition {
        let outcome = score.accept(event)
        switch outcome {
        case .duplicate, .rejected(.differentGame): break
        default: events.append(event)
        }
        return outcome
    }

    /// Slot search bounds come from independent observations, never a score-change timestamp.
    /// Every possibly competing slot must be supplied, even if its score/order is unknown.
    @discardableResult
    mutating func measure(_ snapshot: Snapshot) throws -> Matcher.Result {
        switch score.phase {
        case .waitingForStart, .finished, .stopped: throw Failure.invalidSnapshot
        default: break
        }
        guard snapshot.scope == .init(gameID: gameID, recordingID: recordingID),
              snapshot.decisionTime >= 0, snapshot.receiptCutoff >= 0,
              snapshot.slots.allSatisfy({ $0.position.throwInGame != nil && $0.candidate.id.uuid.6 >> 4 != 0xF }),
              Set(snapshot.slots.map(\.position)).count == snapshot.slots.count,
              Set(snapshot.slots.map(\.candidate.id)).count == snapshot.slots.count else {
            throw Failure.invalidSnapshot
        }
        let scored = Set(score.throwsInOrder.map(\.position))
        var staged = self
        let result = Matcher.match(.init(scope: snapshot.scope, connections: snapshot.connections,
            slots: snapshot.slots.map(\.candidate), observations: snapshot.observations,
            receiptCutoff: snapshot.receiptCutoff, decisionTime: snapshot.decisionTime), policy: policy)
        guard snapshot.decisionTime >= snapshot.receiptCutoff else { return result }

        for (slot, match) in zip(snapshot.slots, result.throwsInOrder) {
            guard scored.contains(slot.position) else { continue }
            let id = slot.candidate.id
            if let previous = staged.throwIDs[slot.position], previous != id {
                throw Failure.conflictingMeasurement
            }
            if staged.throwIDs.contains(where: { $0.key != slot.position && $0.value == id }) {
                throw Failure.conflictingMeasurement
            }
            if staged.measurements[slot.position] != nil {
                // Earlier closed decisions are immutable. Live retries cannot revise history.
                continue
            }
            let row = try staged.measurement(slot.position, match, in: snapshot)
            for candidate in row.candidateIDs {
                if let owner = staged.candidateOwners[candidate], owner != id {
                    throw Failure.conflictingMeasurement
                }
                staged.candidateOwners[candidate] = id
            }
            staged.throwIDs[slot.position] = id
            staged.measurements[slot.position] = row
        }
        self = staged
        return result
    }

    func assess(after position: CountUpCore.Position, prior: [CountUpHistory.Game] = []) throws -> Assessment {
        let current = comparisonRecords.filter { $0.position <= position }.map(\.evidence)
        let compatible = prior.filter {
            $0.gameID != gameID && $0.configuration == configuration && $0.reconciledTotal != nil
        }
        let priorRecords = compatible.flatMap(\.comparisonRecords)
        let priorIDs = Set(priorRecords.map(\.gameID))
        let statistics = try CoachingEvidence.evaluate(comparison, records: priorRecords + current, priorGameIDs: priorIDs)
        let advice: Advice?
        if let measurement = measurements[position], measurement.complete,
           measurement.front?.verifiedBounds != nil, measurement.side?.verifiedBounds != nil,
           case let .provisionalTrial(group) = statistics.decision {
            advice = .init(contentID: "countup.front-elbow.\(group.rawValue).v1", throwID: measurement.evidence.id,
                group: group, statistics: statistics, priorGameIDs: priorIDs.sorted { $0.uuidString < $1.uuidString })
        } else {
            advice = nil
        }
        return .init(statistics: statistics, advice: advice, priorThrowCount: priorRecords.count)
    }

    func presentation(after position: CountUpCore.Position, nowUS: Matcher.Tick,
                      prior: [CountUpHistory.Game] = []) throws -> CountUpHistory.Presentation? {
        switch score.phase {
        case .receivingThrows, .roundEnded, .collecting, .awaitingFinish: break
        default: return nil
        }
        guard let row = measurements[position], let impact = row.impactUS,
              nowUS >= row.decisionUS, nowUS >= impact.upperBound,
              nowUS - impact.lowerBound <= policy.maximumDisplayDelay,
              let advice = try assess(after: position, prior: prior).advice else { return nil }
        return .init(schemaVersion: 1, gameID: gameID, position: position, advice: advice,
                     impactUS: impact, playerID: configuration.conditions.playerID)
    }

    var comparisonRecords: [(position: CountUpCore.Position, evidence: CoachingEvidence.Throw)] {
        score.throwsInOrder.map { record in
            let position = record.position
            let row = measurements[position]?.evidence ?? .init(id: unmeasuredID(position), gameID: gameID,
                conditions: configuration.conditions, frontElbowHeight: nil, sideElbowAngleDegrees: nil,
                landing: .unmeasured(onBoardConfirmed: false, verifiedBoundsMM: nil))
            return (position, row)
        }
    }

    private var comparison: CoachingEvidence.Comparison {
        .init(gameID: gameID, conditions: configuration.conditions, frontElbowHeightBoundary: configuration.frontBoundary,
              sideElbowAngleDegrees: configuration.sideAngleDegrees)
    }

    /// Reserved placeholder domain for registered positions without a closed measurement snapshot.
    private func unmeasuredID(_ position: CountUpCore.Position) -> UUID {
        var bits = gameID.uuid
        bits.6 = (bits.6 & 0x0F) | 0xF0
        bits.15 ^= UInt8(position.throwInGame ?? 0)
        return UUID(uuid: bits)
    }

    private func measurement(_ position: CountUpCore.Position, _ row: Matcher.ThrowResult,
                             in snapshot: Snapshot) throws -> Measurement {
        let id = row.slot.id
        let impact = row.impact.observation
        let board = impact.flatMap { snapshot.board[$0.id] }
        let distance: Board.Measurement?
        let missing: DistanceMissing?
        if let board {
            switch Board.evaluate(board.evidence, calibration: board.calibration, state: board.state,
                                  dartsliveHomeScore: nil).outcome {
            case .confirmedPoint(let value): distance = value; missing = nil
            case .noDistance(let reason): distance = nil; missing = .board(reason)
            case .zoneCandidate: distance = nil; missing = .zoneOnly
            }
        } else {
            distance = nil; missing = impact == nil ? .unmatchedImpact : .noBoardEvidence
        }
        let landing: CoachingEvidence.Landing
        switch row.slot.disposition {
        case .offBoard, .bounced:
            guard distance == nil else { throw Failure.invalidSnapshot }
            landing = .confirmedOffBoardOrBounce
        case .retained, .unknown:
            if let distance {
                landing = .measured(centerDistanceMM: distance.distanceMM, verifiedBoundsMM: distance.distanceIntervalMM)
            } else {
                landing = .unmeasured(onBoardConfirmed: row.slot.disposition == .retained, verifiedBoundsMM: nil)
            }
        }
        let release = row.release.observation?.capture
        let deadline = Double(snapshot.receiptCutoff) / 1_000_000
        let front = try feature(row.front, release: release, deadline: deadline, throwID: id, pose: snapshot.pose, role: .front)
        let side = try feature(row.side, release: release, deadline: deadline, throwID: id, pose: snapshot.pose, role: .side)
        return .init(position: position, evidence: .init(id: id, gameID: gameID, conditions: configuration.conditions,
            frontElbowHeight: front?.verifiedBounds, sideElbowAngleDegrees: side?.verifiedBounds, landing: landing),
            distance: distance, distanceMissing: missing, front: front, side: side, decisionUS: snapshot.decisionTime,
            impactUS: impact?.capture, releaseUS: release,
            impact: .init(row.impact), release: .init(row.release), frontMatch: .init(row.front), sideMatch: .init(row.side),
            candidateIDs: [impact, row.release.observation, row.front.observation, row.side.observation].compactMap { $0?.id })
    }

    private func feature(_ decision: Matcher.Decision, release: Matcher.Interval?, deadline: Double, throwID: UUID,
                         pose: [UUID: PoseInput], role: Pose.ViewRole) throws -> Feature? {
        guard let observation = decision.observation, let release, let input = pose[observation.id],
              let coverage = observation.capture, input.view.connectionEpoch == observation.connectionID,
              input.view.role == role, input.relativeClockErrorSeconds.isFinite,
              input.relativeClockErrorSeconds >= 0 else { return nil }
        let arm: Pose.ThrowingArm = configuration.conditions.throwingArm == .left ? .left : .right
        let lo = Double(release.lowerBound) / 1_000_000
        let hi = Double(release.upperBound) / 1_000_000
        guard Double(coverage.lowerBound) / 1_000_000 <= lo - 0.3 - input.relativeClockErrorSeconds,
              Double(coverage.upperBound) / 1_000_000 >= hi - 0.05 + input.relativeClockErrorSeconds else { return nil }
        let poseReceipt = min(deadline, Double(observation.receivedAt) / 1_000_000)
        guard let result = try Pose.evaluateRange(input.view, throwID: throwID, arm: arm, releaseSeconds: lo...hi,
            relativeClockErrorSeconds: input.relativeClockErrorSeconds, deadline: poseReceipt, featureError: input.featureError) else { return nil }
        return .init(value: result.value, verifiedBounds: result.verifiedBounds,
                     validSamples: result.validSamples, expectedSamples: result.expectedSamples)
    }
}
