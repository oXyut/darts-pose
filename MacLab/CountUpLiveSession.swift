import Foundation

/// Normalized input boundary shared by the Mac screen and synthetic game replay.
/// Producers report capture time on the Mac monotonic clock in microseconds.
struct CountUpLiveSession {
    typealias Tick = ThrowEventMatcher.Tick
    typealias Position = CountUpCore.Position
    typealias Scope = ThrowEventMatcher.Scope
    typealias Observation = ThrowEventMatcher.Observation

    typealias ScoreRow = CountUpHistory.ScoreRow

    struct DisplayProof {
        let normalizedSource: String
        let referenceSource: String
        let normalized: [ScoreRow]
        let reference: [ScoreRow]
        let identifiesGameAndCollection: Bool

        var passes: Bool {
            let positions = normalized.compactMap { $0.position.throwInGame }
            let points = normalized.map(\.points)
            return !normalizedSource.isEmpty && !referenceSource.isEmpty && normalizedSource != referenceSource
                && normalized == reference && positions.count == normalized.count
                && zip(positions, positions.dropFirst()).allSatisfy { $1 == $0 + 1 }
                && points.allSatisfy { (0...60).contains($0) } && points.contains(0)
                && zip(points, points.dropFirst()).contains { $0 == $1 }
                && identifiesGameAndCollection
        }
    }

    struct PoseProof {
        let valid: Int
        let expected: Int
        let maximumGapSeconds: Double
        let periodSeconds: Double
        let windowSeconds: Double
        let independentGeometryError: Double

        var passes: Bool {
            expected >= valid && valid >= 6 && expected <= 1_000 && valid * 5 >= expected * 4
                && (0..<0.05).contains(periodSeconds) && periodSeconds > 0
                && (0...0.001).contains(abs(windowSeconds - 0.25))
                && (0...(2 * periodSeconds)).contains(maximumGapSeconds)
                && independentGeometryError.isFinite && independentGeometryError >= 0
        }
    }

    struct Preparation {
        let display: DisplayProof?
        let front: PoseProof?
        let side: PoseProof?
        let boardCalibration: BoardDistanceValidation.ValidatedCalibration?
        let connections: [ThrowEventMatcher.Source: ThrowEventMatcher.Connection]
        /// Upper limits verified for the current connected sources, inclusive of clock conversion uncertainty.
        let clockErrorUS: [ThrowEventMatcher.Source: Tick]
        let preservesOriginals: Bool
        let configuration: CountUpIntegration.Configuration
        let flightTimeUS: ThrowEventMatcher.Interval
        var releaseDetectorValidated = false

        func problems(nowUS: Tick, storageReady: Bool) -> [String] {
            var reasons: [String] = []
            if display?.passes != true { reasons.append("投別採点を独立に照合できていません。") }
            if front?.passes != true { reasons.append("正面姿勢の有効率・撮影間隔を確認してください。") }
            if side?.passes != true { reasons.append("側面姿勢の有効率・撮影間隔を確認してください。") }
            if boardCalibration == nil { reasons.append("独立点で検証した盤面補正が必要です。") }
            if ![ThrowEventMatcher.Source.board, .front, .side].allSatisfy({ source in
                guard let begin = connections[source]?.calibratedFrom, let error = clockErrorUS[source] else { return false }
                return begin >= 0 && begin <= nowUS && (0...15_000).contains(error)
            }) { reasons.append("盤面と両視点の時計誤差を確認してください。") }
            if !releaseDetectorValidated { reasons.append("手と矢の分離を直接確認するリリース検出と時刻精度の検証が必要です。") }
            if !preservesOriginals { reasons.append("元観測の保存経路を確認してください。") }
            if !storageReady { reasons.append("Macの保存先と空き容量を確認してください。") }
            return reasons
        }
    }

    struct BoardBatch {
        let observations: [Observation]
        let evidence: [UUID: CountUpIntegration.BoardInput]
        /// Independent impact search windows, including any competing throws.
        let slots: [CountUpIntegration.IndexedSlot]
    }

    struct PoseBatch {
        let observations: [Observation]
        let evidence: [UUID: CountUpIntegration.PoseInput]
    }

    enum Input {
        case display(CountUpIntegration.DisplayRead, eventID: String, observedAtUS: Tick)
        case scoreEvent(CountUpCore.Event)
        case throwOrder(Position, eventID: String, observedAtUS: Tick)
        case collection(round: Int, started: Bool, eventID: String, observedAtUS: Tick)
        case reference(ScoreRow, source: String)
        case drained
        case board(BoardBatch)
        case pose(PoseBatch)
        /// Declare a closed observation window after allowing for relevant in-flight packets.
        case closeMatch(receiptCutoffUS: Tick)
        case originals(ObservationArchive.Batch)
        case speechOpportunity(safeUntilUS: Tick)
        case stanceStarted
        case sourceFailed
    }

    enum End: String, Codable {
        case finish, operatorStopped, sourceFailed, captureFailed, storageFailed, startTimeout, gameTimeout
    }

    struct Projection {
        var phase = CountUpCore.Phase.waitingForStart
        var position: Position?
        var points: Int?
        var measurement: CountUpIntegration.Measurement?
        var assessment: CountUpIntegration.Assessment?
        var presentation: CountUpHistory.Presentation?
        var speechDeadlineUS: Tick?
        var presentationCount = 0
        var end: End?
    }

    enum Failure: Error { case invalidInput, preparation([String]) }

    static let startTimeoutUS: Tick = 60_000_000
    static let gameTimeoutUS: Tick = 720_000_000
    static let recoverySeconds: Double = 180
    static let minimumFreeBytes: Int64 = 8_000_000_000

    let scope: Scope
    let history: CountUpHistory
    private var integration: CountUpIntegration
    private let connections: [ThrowEventMatcher.Source: ThrowEventMatcher.Connection]
    private let referenceSource: String
    private let prior: [CountUpHistory.Game]
    private let capturedAtUS: Tick
    private var observations: [UUID: Observation] = [:]
    private var board: [UUID: CountUpIntegration.BoardInput] = [:]
    private var pose: [UUID: CountUpIntegration.PoseInput] = [:]
    private var positions: [Position: CountUpIntegration.IndexedSlot] = [:]
    private var rawViews: Set<ObservationArchive.View> = []
    private var rawIDs: Set<UUID> = []
    private var reference: [Position: Int] = [:]
    private var referenceConflict = false
    private var safeSpeechEndUS: Tick?
    private(set) var projection = Projection()
    private(set) var didDrain = false

    init(scope: Scope, preparation: Preparation, history: CountUpHistory,
         storageReady: Bool, capturedAtUS: Tick) throws {
        let problems = preparation.problems(nowUS: capturedAtUS, storageReady: storageReady)
        guard problems.isEmpty, let display = preparation.display else { throw Failure.preparation(problems) }
        self.scope = scope
        self.history = history
        self.capturedAtUS = capturedAtUS
        connections = preparation.connections
        referenceSource = display.referenceSource
        prior = try history.games()
        integration = try .init(gameID: scope.gameID, recordingID: scope.recordingID, configuration: preparation.configuration,
            flightTimeUS: preparation.flightTimeUS, readiness: .init(calibratedBoard: true, frontAndSidePoseReady: true,
                synchronizedSources: true, independentlyReadableThrowScores: true, storageReady: true))
    }

    mutating func receive(_ input: Input, at nowUS: Tick) throws {
        guard nowUS >= capturedAtUS else { throw Failure.invalidInput }
        // Source drains can deliver original observations and the independent reference during collection.
        switch input {
        case .originals(let batch):
            let source: ThrowEventMatcher.Source
            switch batch.stream.view {
            case .board: source = .board
            case .front: source = .front
            case .side: source = .side
            }
            guard batch.gameID == scope.gameID, batch.stream.connectionEpoch == connections[source]?.id,
                  batch.frames.count <= 240, batch.candidates.count <= 256 else {
                throw Failure.invalidInput
            }
            try history.archive.save(batch)
            rawIDs.insert(batch.id)
            rawViews.insert(batch.stream.view)
            return
        case .reference(let row, let source):
            guard source == referenceSource, row.position.throwInGame != nil, (0...60).contains(row.points) else {
                throw Failure.invalidInput
            }
            if let previous = reference[row.position], previous != row.points { referenceConflict = true }
            reference[row.position] = row.points
            return
        case .drained:
            guard projection.end != nil else { throw Failure.invalidInput }
            didDrain = true
            return
        default: break
        }
        tick(nowUS)
        guard projection.end == nil else { return }
        switch input {
        case let .display(read, id, time):
            guard validTime(time, nowUS) else { throw Failure.invalidInput }
            integration.acceptDisplay(read, eventID: id, observedAtUS: time)
            refreshScore()
            if integration.score.phase == .finished { stop(.finish, at: nowUS) }
        case .scoreEvent(let event):
            guard event.gameID == scope.gameID.uuidString, event.evidence.source == .scoringDisplay,
                  let time = Tick(exactly: event.evidence.observedAt / 1_000), validTime(time, nowUS)
            else { throw Failure.invalidInput }
            integration.accept(event)
            refreshScore()
            if integration.score.phase == .finished { stop(.finish, at: nowUS) }
        case let .throwOrder(position, id, time):
            try record(.throwObserved(order: .known(position), score: .unknown(.notObserved)),
                       source: .throwDetection, eventID: id, time: time, now: nowUS)
            refreshScore()
        case let .collection(round, started, id, time):
            try record(started ? .collectionStarted(round: round) : .collectionCompleted(round: round),
                       source: .gameControl, eventID: id, time: time, now: nowUS)
            refreshScore()
        case .board(let batch):
            guard batch.observations.allSatisfy({ $0.kind == .impact }) else { throw Failure.invalidInput }
            try append(batch.observations)
            for (id, evidence) in batch.evidence where observations[id]?.kind == .impact { board[id] = evidence }
            for slot in batch.slots {
                if let old = positions[slot.position], old.candidate.id != slot.candidate.id { throw Failure.invalidInput }
                positions[slot.position] = slot
            }
        case .pose(let batch):
            guard batch.observations.allSatisfy({ $0.kind != .impact }) else { throw Failure.invalidInput }
            try append(batch.observations)
            for (id, evidence) in batch.evidence where observations[id] != nil { pose[id] = evidence }
        case .closeMatch(let cutoff):
            try closeMatch(cutoff: cutoff, now: nowUS)
        case .speechOpportunity(let until):
            safeSpeechEndUS = until > nowUS ? until : nil
        case .stanceStarted:
            safeSpeechEndUS = nil
            projection.speechDeadlineUS = nil
        case .sourceFailed:
            stop(.sourceFailed, at: nowUS)
        case .reference, .originals, .drained:
            break
        }
    }

    mutating func tick(_ nowUS: Tick) {
        guard projection.end == nil, nowUS >= capturedAtUS else { return }
        if projection.speechDeadlineUS.map({ nowUS >= $0 }) == true { projection.speechDeadlineUS = nil }
        let elapsed = nowUS - capturedAtUS
        if elapsed >= Self.gameTimeoutUS {
            stop(.gameTimeout, at: nowUS)
        } else if elapsed >= Self.startTimeoutUS, integration.score.phase == .waitingForStart {
            stop(.startTimeout, at: nowUS)
        }
    }

    mutating func stop(_ reason: End, at nowUS: Tick) {
        guard projection.end == nil else { return }
        projection.end = reason
        projection.speechDeadlineUS = nil
        projection.presentation = nil
        if reason != .finish {
            let coreReason: CountUpCore.StopReason
            switch reason {
            case .operatorStopped: coreReason = .operatorStopped
            case .sourceFailed: coreReason = .disconnected
            case .startTimeout, .gameTimeout: coreReason = .recordingLimit
            default: coreReason = .other
            }
            try? record(.stop(coreReason), source: .gameControl, eventID: "stop-\(scope.gameID)", time: nowUS, now: nowUS)
            refreshScore()
        }
    }

    func save(captureFilesComplete: Bool = true) throws -> CountUpHistory.Game {
        guard let end = projection.end else { throw Failure.invalidInput }
        let result = integration.score.throwsInOrder
        let agreed = !referenceConflict && reference.count == CountUpCore.throwCount
            && result.count == reference.count && result.allSatisfy { $0.score.points == reference[$0.position] }
        let referenceRows = reference.map { ScoreRow(position: $0.key, points: $0.value) }.sorted { $0.position < $1.position }
        return try history.save(integration, live: .init(end: end.rawValue, independentlyAgreed: agreed,
            referenceSource: referenceSource, reference: referenceRows,
            rawBatchIDs: rawIDs.sorted { $0.uuidString < $1.uuidString },
            originalsCoverAllViews: rawViews == [.board, .front, .side], captureFilesComplete: captureFilesComplete))
    }

    private mutating func append(_ inputs: [Observation]) throws {
        for candidate in inputs {
            guard candidate.scope == scope else { throw Failure.invalidInput }
            if let previous = observations[candidate.id], previous != candidate { throw Failure.invalidInput }
            observations[candidate.id] = candidate
        }
    }

    private mutating func closeMatch(cutoff: Tick, now: Tick) throws {
        guard cutoff >= capturedAtUS, cutoff <= now else { throw Failure.invalidInput }
        guard integration.score.phase != .waitingForStart else { return }
        let previous = integration.measurements
        try integration.measure(.init(scope: scope, connections: connections,
            slots: positions.values.sorted { $0.position < $1.position },
            observations: observations.values.sorted { $0.id.uuidString < $1.id.uuidString },
            board: board, pose: pose, receiptCutoff: cutoff, decisionTime: now))
        guard let position = integration.measurements.keys.filter({ previous[$0] == nil }).max(),
              projection.position.map({ position >= $0 }) ?? true else { return }
        refreshScore()
        guard projection.position == position else { return }
        projection.assessment = try integration.assess(after: position, prior: prior)
        if let presentation = try integration.presentation(after: position, nowUS: now, prior: prior),
           try history.reserveFirstPresentation(presentation) {
            projection.presentation = presentation
            projection.presentationCount += 1
            projection.speechDeadlineUS = safeSpeechEndUS.flatMap { $0 > now ? $0 : nil }
        }
    }

    private mutating func refreshScore() {
        projection.phase = integration.score.phase
        let latest = integration.score.throwsInOrder.last
        if latest?.position != projection.position {
            projection.assessment = nil
            projection.presentation = nil
            projection.speechDeadlineUS = nil
        }
        projection.position = latest?.position
        projection.points = latest?.score.points
        projection.measurement = latest.flatMap { integration.measurements[$0.position] }
    }

    private func validTime(_ time: Tick, _ now: Tick) -> Bool { time >= capturedAtUS && time <= now }

    private mutating func record(_ input: CountUpCore.Input, source: CountUpCore.Source,
                                 eventID: String, time: Tick, now: Tick) throws {
        guard validTime(time, now), time <= Int64.max / 1_000 else { throw Failure.invalidInput }
        integration.accept(.init(gameID: scope.gameID.uuidString,
            evidence: .init(eventID: eventID, source: source, observedAt: UInt64(time) * 1_000), input: input))
    }
}

/// The live app has no synthetic provider. Each adapter contributes to this bridge after preparation.
struct CountUpLiveAdapters {
    let prepare: () throws -> CountUpLiveSession.Preparation
    let start: (CountUpLiveSession.Scope, @escaping (CountUpLiveSession.Input) -> Void) -> Void
    /// Requests the producers to emit pending originals and the independent reconciliation rows.
    let stop: () -> Void
    /// Releases handlers after the recovery period.
    let finish: () -> Void
}
