import Foundation

@main
enum CountUpIntegrationSmoke {
    typealias Session = CountUpIntegration
    typealias Core = CountUpCore
    typealias Matcher = ThrowEventMatcher
    typealias Pose = TwoViewPoseFeatures
    typealias Tap = CaptureObservationTap

    static let readiness = Session.Readiness(calibratedBoard: true, frontAndSidePoseReady: true,
        synchronizedSources: true, independentlyReadableThrowScores: true, storageReady: true)
    static let configuration = Session.Configuration(conditions: .init(playerID: "synthetic", aimID: "bull",
        throwingArm: .right, equipmentID: "fixture-darts", captureCompatibilityID: "fixture-cameras"),
        algorithmRevision: "fixture-1", frontBoundary: 0, sideAngleDegrees: 110...150)
    static let basis = Tap.ImageBasis(version: 1, width: 1920, height: 1080, inputOrientation: "up",
        mirrored: false, space: "mediapipe-normalized-input-xy", estimatorRevision: "synthetic")

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = CountUpHistory(root: root)
        let empty = try history.games()
        precondition(empty.isEmpty)
        do {
            _ = try newGame(readiness: .init(calibratedBoard: true, frontAndSidePoseReady: true,
                synchronizedSources: true, independentlyReadableThrowScores: false, storageReady: true))
            preconditionFailure("Aggregate-only scoring must not make the game ready")
        } catch Session.Failure.notReady {}
        var session = try newGame()
        let board = try calibration()
        let start: Int64 = 1_000_000
        display(.started, at: start, to: &session)
        let startScores = [0, 20, 20, 20, 0, 20]
        var expectedTotal = 0
        var savedPresentation: CountUpHistory.Presentation?
        for index in 0..<Core.throwCount {
            let pos = position(index)
            let impactUS = start + Int64(index + 1) * 4_000_000
            let points = index < startScores.count ? startScores[index] : 20
            expectedTotal += points
            if index == 1 { display(.visibility(false), at: impactUS - 100, to: &session) }
            if index == 2 { display(.visibility(true), at: impactUS - 100, to: &session) }
            send(.throwObserved(order: .known(pos), score: .unknown(.displayUnavailable)),
                 .throwDetection, at: impactUS, to: &session)
            if index == 1 { precondition(session.score.throwsInOrder.last?.score.points == nil) }
            let snapshot = input(session, position: pos, impactUS: impactUS, calibration: board,
                                 higher: index.isMultiple(of: 2), offBoard: index == 0)
            let bound = try session.measure(snapshot)
            precondition(bound.throwsInOrder.count == 1 && bound.rejections.isEmpty)
            _ = try session.measure(snapshot)
            display(.individual(position: pos, points: points), at: impactUS + 20_000, to: &session)
            if index == 6 {
                let presentation = try session.presentation(after: pos, nowUS: impactUS + 250_000)
                guard let presentation else { preconditionFailure("Expected three eligible throws in each group") }
                precondition(presentation.advice.group == .higherElbow)
                precondition(presentation.advice.screenText.hasSuffix(presentation.advice.audioText))
                precondition(presentation.advice.statistics.counts.confirmedOffBoardOrBounce == 1)
                let expired = try session.presentation(after: pos, nowUS: impactUS + 2_000_001)
                precondition(expired == nil)
                try checkTiming(presentation, impactUS: impactUS, next: position(index + 1), history: history)
                savedPresentation = presentation
            }
            if pos.throwInRound == Core.throwsPerRound {
                send(.collectionStarted(round: pos.round), .gameControl, at: impactUS + 1_000_000, to: &session)
                send(.collectionCompleted(round: pos.round), .gameControl, at: impactUS + 2_000_000, to: &session)
            }
        }
        precondition(session.score.phase == .awaitingFinish && session.score.unfilledThrowSlots == 0)
        precondition(session.measurements.values.filter(\.complete).count == 23)
        precondition(session.measurements[position(0)]?.distance == nil)
        let finishUS = start + 100_000_000
        display(.finished(total: expectedTotal), at: finishUS, to: &session)
        precondition(finishUS - start > 30_000_000)
        precondition(session.score.throwsInOrder.map { $0.score.points }.prefix(6).elementsEqual(startScores.map(Optional.some)))
        precondition(session.score.reconciledTotal == expectedTotal)
        let stored = try history.save(session)
        let retried = try history.save(session)
        precondition(stored == retried)
        let reopened = CountUpHistory(root: root)
        let reloaded = try reopened.games()
        precondition(reloaded == [stored])
        guard let savedPresentation else { preconditionFailure("Missing original presentation fixture") }
        let repeated = try reopened.reserveFirstPresentation(savedPresentation)
        let timing = try reopened.timing(savedPresentation)
        precondition(!repeated && timing.provenance == .synthetic && timing.result.delivery == .screenAndAudioOnTime)

        var nextGame = try newGame()
        display(.started, at: start, to: &nextGame)
        let pos = position(0)
        let impactUS = start + 4_000_000
        display(.individual(position: pos, points: 20), at: impactUS, to: &nextGame)
        try nextGame.measure(input(nextGame, position: pos, impactUS: impactUS, calibration: board, higher: true))
        let without = try nextGame.assess(after: pos)
        let with = try nextGame.assess(after: pos, prior: reloaded)
        precondition(without.priorThrowCount == 0 && without.advice == nil && without.statistics.observedDifferenceMM == nil)
        precondition(with.priorThrowCount == 24 && with.advice?.priorGameIDs == [stored.gameID])
        precondition((with.statistics.observedDifferenceMM ?? 0) < -50)
        let compareOther = try newGame(configuration: .init(conditions: configuration.conditions,
            algorithmRevision: "fixture-2", frontBoundary: 0, sideAngleDegrees: 110...150))
        let other = try compareOther.assess(after: pos, prior: reloaded)
        precondition(other.priorThrowCount == 0)

        var missing = try newGame()
        display(.started, at: start, to: &missing)
        send(.throwObserved(order: .known(pos), score: .unknown(.displayUnavailable)),
             .throwDetection, at: impactUS, to: &missing)
        let late = input(missing, position: pos, impactUS: impactUS, calibration: board, higher: true, staleSide: true)
        let lateMatch = try missing.measure(late)
        precondition(lateMatch.rejections.map(\.reason) == [.inactiveConnection])
        precondition(missing.measurements[pos]?.distance != nil && missing.measurements[pos]?.side == nil)
        let partial = try missing.assess(after: pos, prior: reloaded)
        precondition(partial.advice == nil)
        display(.totalOnly(round: 1, points: 20), at: impactUS + 200_000,
            expected: .unmatched(.aggregateOnly), to: &missing)
        display(.finished(total: 20), at: impactUS + 1_000_000, to: &missing)
        let incomplete = try history.save(missing)
        precondition(incomplete.reconciledTotal == nil && incomplete.scoreRows[0].score.points == nil)
        try liveEntry(root.appendingPathComponent("live-entry", isDirectory: true), board: board)
        try liveEntry(root.appendingPathComponent("missing-originals", isDirectory: true), board: board, missingSideTail: true)
        print("Synthetic Count Up: 24 throws, 8 rounds, \(expectedTotal) points, 23 complete measurements, 24 history rows reused")
    }

    static func checkTiming(_ presentation: CountUpHistory.Presentation, impactUS: Int64,
                            next: Core.Position, history: CountUpHistory) throws {
        let stance = CountUpHistory.Presentation.Stance(gameID: presentation.gameID, position: next,
            startUS: (impactUS + 1_700_000)...(impactUS + 1_710_000))
        let screen = (impactUS + 250_000)...(impactUS + 255_000)
        let audibleEnd = (impactUS + 1_100_000)...(impactUS + 1_200_000)
        let full = try presentation.assessTiming(screenUS: screen, audioStartUS: screen, audio: .audibleEnd(audibleEnd),
            nextStance: stance, noLaterThrowConfirmed: false, provenance: .synthetic)
        precondition(full.result.screen == .onTime && full.result.audio == .onTime)
        let lateScreen = try presentation.assessTiming(screenUS: (impactUS + 1_999_999)...(impactUS + 2_000_001),
            audioStartUS: screen, audio: .audibleEnd(audibleEnd),
            nextStance: stance, noLaterThrowConfirmed: false, provenance: .synthetic)
        precondition(lateScreen.result.screen == .outsideWindow && lateScreen.result.audio == .onTime)
        let interrupted = try presentation.assessTiming(screenUS: screen, audioStartUS: screen, audio: .interrupted,
            nextStance: stance, noLaterThrowConfirmed: false, provenance: .synthetic)
        precondition(interrupted.result.screen == .onTime && interrupted.result.audio == .interrupted &&
            interrupted.result.delivery == .screenOnly)
        let unknownEnd = try presentation.assessTiming(screenUS: screen, audioStartUS: screen, audio: .endUnknown,
            nextStance: stance, noLaterThrowConfirmed: false, provenance: .synthetic)
        precondition(unknownEnd.result.audio == .endUnknown)
        let overlappingEnd = try presentation.assessTiming(screenUS: screen, audioStartUS: screen,
            audio: .audibleEnd((impactUS + 1_600_000)...(impactUS + 1_701_000)),
            nextStance: stance, noLaterThrowConfirmed: false, provenance: .synthetic)
        precondition(overlappingEnd.result.audio == .outsideWindow)
        let finish = try presentation.assessTiming(screenUS: screen, audioStartUS: screen, audio: .audibleEnd(audibleEnd),
            nextStance: nil, noLaterThrowConfirmed: true, provenance: .synthetic)
        precondition(finish.result.audio == .noNextThrowInGame)
        let reserved = try history.reserveFirstPresentation(presentation)
        precondition(reserved)
        try history.recordFirstExposure(screen, channel: .screen, provenance: .synthetic, for: presentation)
        let reopened = CountUpHistory(root: history.archive.root)
        let first = try reopened.firstExposure(presentation, channel: .screen)
        let retry = try reopened.reserveFirstPresentation(presentation)
        precondition(first.timeUS == screen && !retry)
        try history.saveTiming(full, for: presentation)
        let audio = try reopened.firstExposure(presentation, channel: .audio)
        precondition(audio.timeUS == screen && audio.provenance == .synthetic)
    }

    static func newGame(configuration: Session.Configuration = configuration,
                        readiness: Session.Readiness = readiness) throws -> Session {
        try Session(gameID: UUID(), recordingID: UUID(), configuration: configuration,
                    flightTimeUS: 100_000...220_000, readiness: readiness)
    }

    static func position(_ index: Int) -> Core.Position { .init(round: index / 3 + 1, throwInRound: index % 3 + 1) }

    static func send(_ input: Core.Input, _ source: Core.Source, at time: Int64,
                     expected: Core.Disposition = .accepted, to session: inout Session) {
        let event = Core.Event(gameID: session.gameID.uuidString,
            evidence: .init(eventID: UUID().uuidString, source: source, observedAt: UInt64(time) * 1_000), input: input)
        precondition(session.accept(event) == expected)
        precondition(session.accept(event) == .duplicate)
    }

    static func display(_ read: Session.DisplayRead, at time: Int64,
                        expected: Core.Disposition = .accepted, to session: inout Session) {
        let id = UUID().uuidString
        precondition(session.acceptDisplay(read, eventID: id, observedAtUS: time) == expected)
        precondition(session.acceptDisplay(read, eventID: id, observedAtUS: time) == .duplicate)
    }

    static func project(_ x: Double, _ y: Double) -> BoardPoint { .init(x: 0.5 + x * 0.4, y: 0.5 + y * 0.4) }

    static func calibration() throws -> BoardDistanceValidation.ValidatedCalibration {
        let points = [project(0, -1), project(1, 0), project(0, 1), project(-1, 0), project(0, 0)]
            + [0.04, 0.09, 0.54, 0.60, 0.94].map { project($0, 0) }
        let board = try BoardCalibration(points: points, diameterMM: 340)
        return try .init(board, revision: UUID(), knownPoints: [
            .init(imagePoint: project(0.3, -0.4), locationMM: .init(x: 51, y: 68), referenceUncertaintyMM: 0.5)
        ], maximumKnownPointErrorMM: 10, validatedDistanceErrorBoundMM: 2)
    }

    static func input(_ session: Session, position: Core.Position, impactUS: Int64,
                      calibration: BoardDistanceValidation.ValidatedCalibration, higher: Bool,
                      offBoard: Bool = false, staleSide: Bool = false) -> Session.Snapshot {
        input(scope: .init(gameID: session.gameID, recordingID: session.recordingID), position: position,
              impactUS: impactUS, calibration: calibration, higher: higher, offBoard: offBoard, staleSide: staleSide,
              boardEpoch: UUID(), frontEpoch: UUID(), sideEpoch: UUID())
    }

    static func input(scope: Matcher.Scope, position: Core.Position, impactUS: Int64,
                      calibration: BoardDistanceValidation.ValidatedCalibration, higher: Bool,
                      offBoard: Bool = false, staleSide: Bool = false,
                      boardEpoch: UUID, frontEpoch: UUID, sideEpoch: UUID) -> Session.Snapshot {
        let id = UUID()
        let release = impactUS - 160_000
        let received = impactUS + 100_000
        let cutoff = impactUS + 200_000
        func observation(_ kind: Matcher.Kind, _ connection: UUID, _ capture: Matcher.Interval) -> Matcher.Observation {
            .init(id: UUID(), scope: scope, connectionID: connection, kind: kind, capture: capture, receivedAt: received)
        }
        let impact = observation(.impact, boardEpoch, (impactUS - 20)...(impactUS + 20))
        let releaseObservation = observation(.release(.front), frontEpoch, (release - 20)...(release + 20))
        let front = observation(.poseWindow(.front), frontEpoch, (release - 320_000)...(release - 30_000))
        let side = observation(.poseWindow(.side), staleSide ? UUID() : sideEpoch, (release - 320_000)...(release - 30_000))
        let slot = Matcher.Slot(id: id, disposition: offBoard ? .offBoard : .retained,
            impactSearch: (impactUS - 10_000)...(impactUS + 10_000), displayDeadline: impactUS + 1_999_000)
        let reference = Double(release) / 1_000_000 - 0.34
        let period = 1.0 / 30.0
        func joints(_ role: Pose.ViewRole) -> [Tap.Point] {
            let elbowY: Float = role == .side ? 0.46 : higher ? 0.4 : 0.6
            return [(12, Float(0.4), Float(0.5)), (14, 0.5, elbowY), (16, 0.6, 0.6)].map {
                .init(index: $0.0, x: $0.1, y: $0.2, z: 0, visibility: 0.99, presence: 0.99)
            }
        }
        func pose(_ role: Pose.ViewRole, _ epoch: UUID) -> Session.PoseInput {
            let frames = (0..<13).map { sequence -> Pose.Observation in
                .init(throwID: id, connectionEpoch: epoch, sequence: Int64(sequence),
                    source: .init(native: .init(value: Int64(sequence), scale: 30, epoch: 0), sourceHostSeconds: nil, imageBasis: basis),
                    convertedCaptureSeconds: reference.addingProduct(Double(sequence), period),
                    arrivalSeconds: Double(received) / 1_000_000, disposition: .pose(joints(role)))
            }
            return .init(view: .init(role: role, connectionEpoch: epoch, schedule: .init(referenceSeconds: reference, periodSeconds: period),
                    raster: .init(imageBasis: basis, rotationToUpright: .up), preparationUpperArmPixels: 216,
                    observations: frames), featureError: role == .front ? 0.02 : 2, relativeClockErrorSeconds: 0.0001)
        }
        let tip = BoardDistanceValidation.ConfirmedTip(imagePoint: project((higher ? 20 : 80) / 170.0, 0),
            imageUncertainty: .init(x: 0.0005, y: 0.0005), calibrationRevision: calibration.revision)
        return .init(scope: scope, connections: [.board: .init(id: boardEpoch, calibratedFrom: 0),
                .front: .init(id: frontEpoch, calibratedFrom: 0), .side: .init(id: sideEpoch, calibratedFrom: 0)],
            slots: [.init(position: position, candidate: slot)],
            observations: [impact, releaseObservation, front, side],
            board: [impact.id: .init(evidence: offBoard ? .offBoard : .confirmedTip(tip),
                calibration: calibration, state: .active(revision: calibration.revision))],
            pose: [front.id: pose(.front, frontEpoch), side.id: pose(.side, sideEpoch)],
            receiptCutoff: cutoff, decisionTime: cutoff)
    }
}

extension CountUpIntegrationSmoke {
    static func liveEntry(_ folder: URL, board: BoardDistanceValidation.ValidatedCalibration,
                          missingSideTail: Bool = false) throws {
        typealias Live = CountUpLiveSession
        let history = CountUpHistory(root: folder)
        let start: Int64 = 1_000_000
        let boardID = UUID(), front = UUID(), side = UUID()
        let connections: [Matcher.Source: Matcher.Connection] = [
            .board: .init(id: boardID, calibratedFrom: 0), .front: .init(id: front, calibratedFrom: 0),
            .side: .init(id: side, calibratedFrom: 0)
        ]
        let scope = Matcher.Scope(gameID: UUID(), recordingID: UUID())
        let startSeconds = Double(start) / 1_000_000
        var clocks = poseClockFixture(scope: scope, connection: side, startSeconds: startSeconds)
        let fullRange = clocks.long.clock.certifiedCoverageUS!
        let proofRows = [0, 20, 20].enumerated().map { Live.ScoreRow(position: position($0.offset), points: $0.element) }
        let display = Live.DisplayProof(normalizedSource: "synthetic-parser", referenceSource: "fixture-oracle",
            normalized: proofRows, reference: proofRows, identifiesGameAndCollection: true)
        let pose = Live.PoseProof(valid: 8, expected: 8, maximumGapSeconds: 0.04,
                                 periodSeconds: 1.0 / 30, windowSeconds: 0.25, independentGeometryError: 0.01)
        let preparation = Live.Preparation(display: display, front: pose, side: pose, boardCalibration: board,
            connections: connections, clockErrorUS: [.board: 20, .front: 15_000, .side: 15_000], preservesOriginals: true,
            configuration: configuration, flightTimeUS: 100_000...220_000, releaseDetectorValidated: true,
            poseClockCoverageUS: [.front: fullRange, .side: fullRange])
        var shortPreparation = preparation
        shortPreparation.poseClockCoverageUS[.side] = clocks.short.clock.certifiedCoverageUS
        precondition(!shortPreparation.problems(nowUS: start, storageReady: true).isEmpty)
        do {
            _ = try Live(scope: scope, preparation: shortPreparation, history: history, storageReady: true, capturedAtUS: start)
            preconditionFailure("A short clock may not authorize capture")
        } catch Live.Failure.preparation {}
        func prepared(_ scope: Matcher.Scope) throws -> Live {
            try .init(scope: scope, preparation: preparation, history: history, storageReady: true, capturedAtUS: start)
        }
        precondition(!preparation.problems(nowUS: start, storageReady: false).isEmpty)
        precondition(!Live.DisplayProof(normalizedSource: "same", referenceSource: "same", normalized: proofRows,
                                       reference: proofRows, identifiesGameAndCollection: true).passes)
        precondition(!Live.PoseProof(valid: 6, expected: 8, maximumGapSeconds: 0.04,
                                     periodSeconds: 1.0 / 30, windowSeconds: 0.25, independentGeometryError: 0.01).passes)
        var run = try prepared(scope)
        try run.receive(.display(.started, eventID: "start", observedAtUS: start), at: start)
        let streams = [fixtureStream(.board, boardID), fixtureStream(.front, front), fixtureStream(.side, side)]
        let period = 1.0 / 30
        for stream in streams {
            try run.receive(.originalGrid(.init(view: stream.view, streamID: stream.id,
                connectionID: stream.connectionEpoch, firstSequence: 0, firstMacSeconds: startSeconds,
                periodSeconds: period)), at: start)
            try run.receive(.originals(originals(stream, scope, startSeconds, slots: 0..<1)), at: start)
        }
        var lastConverted = startSeconds
        var total = 0
        var shown = 0
        for index in 0..<24 {
            let pos = position(index)
            let impact = start + Int64(index + 1) * 4_000_000
            let expectedTime = Double(impact) / 1_000_000
            let wire = fixturePoseFrame(clocks.long.setup, slot: (index + 1) * 120)
            if case .accepted(let timing) = clocks.long.ingest(wire, arrivalSeconds: expectedTime + 0.1) {
                precondition(timing.captureMacSeconds > lastConverted && abs(timing.captureMacSeconds - expectedTime) < 1e-9)
                lastConverted = timing.captureMacSeconds
            } else { preconditionFailure("Verified full take clock required for each throw") }
            if index == 0 {
                if case .accepted = clocks.short.ingest(wire, arrivalSeconds: expectedTime + 0.1) {} else {
                    preconditionFailure("The short interval covers the early throw")
                }
            }
            if index == 14 || index == 23 {
                if case .invalid = clocks.short.ingest(wire, arrivalSeconds: expectedTime + 0.1) {} else {
                    preconditionFailure("Short calibration may not extend to the +60 s or last throw")
                }
                let oldEpoch = fixturePoseFrame(clocks.long.setup, slot: (index + 1) * 120 + 1, epoch: -1)
                if case .invalid = clocks.long.ingest(oldEpoch, arrivalSeconds: expectedTime + 0.2) {} else {
                    preconditionFailure("Old native epoch must be rejected")
                }
                clocks.long.discard(beforeMacSeconds: expectedTime - 3)
                let late = fixturePoseFrame(clocks.long.setup, slot: 120)
                if case .invalid = clocks.long.ingest(late, arrivalSeconds: expectedTime + 0.3) {} else {
                    preconditionFailure("Closed historic frames cannot reenter the live buffer")
                }
            }
            if index == 8 {
                run.tick(start + 32_000_000)
                precondition(run.projection.end == nil)
            }
            let openingPoints = [0, 20, 20, 20, 0, 20]
            let points = index < openingPoints.count ? openingPoints[index] : 20
            total += points
            let original = input(scope: scope, position: pos, impactUS: impact, calibration: board,
                higher: index.isMultiple(of: 2), offBoard: index == 0, boardEpoch: boardID, frontEpoch: front, sideEpoch: side)
            try run.receive(.display(.individual(position: pos, points: points), eventID: "score-\(index)",
                                     observedAtUS: impact), at: impact)
            try run.receive(.reference(.init(position: pos, points: points), source: "fixture-oracle"), at: impact)
            try run.receive(.board(.init(observations: original.observations.filter { $0.kind == .impact },
                                        evidence: original.board, slots: original.slots)), at: original.receiptCutoff)
            try run.receive(.pose(.init(observations: original.observations.filter { $0.kind != .impact },
                                       evidence: original.pose)), at: original.receiptCutoff)
            try run.receive(.speechOpportunity(safeUntilUS: impact + 3_500_000), at: original.receiptCutoff)
            try run.receive(.closeMatch(receiptCutoffUS: original.receiptCutoff), at: original.decisionTime)
            precondition(run.projection.points == points && run.projection.position == pos)
            if index > 0 {
                precondition(run.projection.measurement?.complete == true)
            }
            if let presentation = run.projection.presentation {
                shown += 1
                precondition(run.projection.end == nil && run.projection.speechDeadlineUS != nil)
                precondition(presentation.advice.screenText.hasSuffix(presentation.advice.audioText))
                try history.recordFirstExposure((impact + 250_000)...(impact + 250_000),
                                                channel: .screen, provenance: .synthetic, for: presentation)
                try history.recordFirstExposure((impact + 300_000)...(impact + 300_000),
                                                channel: .audio, provenance: .synthetic, for: presentation)
                try run.receive(.stanceStarted, at: impact + 1_000_000)
                precondition(run.projection.speechDeadlineUS == nil)
            }
            if pos.throwInRound == 3 {
                for started in [true, false] {
                    let time = impact + (started ? 1_200_000 : 1_400_000)
                    try run.receive(.collection(round: pos.round, started: started,
                        eventID: "collection-\(index)-\(started)", observedAtUS: time), at: time)
                }
            }
        }
        precondition(shown > 0)
        let finish = start + 100_000_000
        try run.receive(.display(.finished(total: total), eventID: "finish", observedAtUS: finish), at: finish)
        precondition(run.projection.end == .finish)
        let finishSeconds = Double(finish) / 1_000_000
        precondition(clocks.long.clock.covers(mac: startSeconds, through: finishSeconds))
        precondition(!clocks.short.clock.covers(mac: startSeconds, through: finishSeconds))
        let expectedFrames = 3_000
        for stream in streams {
            let last = missingSideTail && stream.view == .side ? 2_700 : expectedFrames
            for first in stride(from: 1, to: last, by: 240) {
                try run.receive(.originals(originals(stream, scope, startSeconds,
                    slots: first..<min(first + 240, last))), at: finish + 1)
            }
        }
        try run.receive(.drained, at: finish + 1)
        let saved = try run.save()
        let reloaded = try CountUpHistory(root: folder).game(scope.gameID)
        precondition(reloaded == saved && reloaded.reconciledTotal == total && reloaded.measurements.count == 24)
        guard let live = reloaded.live, let coverage = live.coverage,
              let sideCoverage = coverage.first(where: { $0.view == .side }) else { preconditionFailure("Missing raw coverage report") }
        precondition(live.captureFilesComplete && live.independentlyAgreed && run.didDrain)
        precondition(coverage.count == 3 && coverage.allSatisfy { $0.expectedSlots == expectedFrames })
        precondition(sideCoverage.savedSlots == (missingSideTail ? 2_700 : expectedFrames))
        precondition(reloaded.eligibleForCoaching == !missingSideTail)
        if missingSideTail {
            guard let expected = sideCoverage.lastExpectedMacSeconds, let saved = sideCoverage.lastSavedMacSeconds else {
                preconditionFailure("Missing end-of-game timestamps")
            }
            precondition(abs(expected - saved - 10) < 1e-9)
        }
        let nextScope = Matcher.Scope(gameID: UUID(), recordingID: UUID())
        var next = try prepared(nextScope)
        try next.receive(.display(.started, eventID: "new-start", observedAtUS: start), at: start)
        let impact = start + 4_000_000
        let first = position(0)
        let evidence = input(scope: nextScope, position: first, impactUS: impact, calibration: board,
                             higher: true, boardEpoch: boardID, frontEpoch: front, sideEpoch: side)
        try next.receive(.display(.individual(position: first, points: 20), eventID: "next-first", observedAtUS: impact), at: impact)
        try next.receive(.board(.init(observations: evidence.observations.filter { $0.kind == .impact },
                                      evidence: evidence.board, slots: evidence.slots)), at: evidence.receiptCutoff)
        try next.receive(.pose(.init(observations: evidence.observations.filter { $0.kind != .impact },
                                     evidence: evidence.pose)), at: evidence.receiptCutoff)
        try next.receive(.closeMatch(receiptCutoffUS: evidence.receiptCutoff), at: evidence.decisionTime)
        precondition(next.projection.assessment?.priorThrowCount == (missingSideTail ? 0 : 24))
        precondition(next.projection.assessment?.advice?.priorGameIDs == (missingSideTail ? nil : [scope.gameID]))
        precondition(next.projection.presentation == nil)
        for (index, reason) in [Live.End.operatorStopped, .sourceFailed, .startTimeout, .gameTimeout].enumerated() {
            var interrupted = try prepared(.init(gameID: UUID(), recordingID: UUID()))
            if reason == .gameTimeout || index < 2 {
                try interrupted.receive(.display(.started, eventID: "start", observedAtUS: start), at: start)
            }
            switch reason {
            case .gameTimeout: interrupted.tick(start + Live.gameTimeoutUS)
            case .startTimeout: interrupted.tick(start + Live.startTimeoutUS)
            case .sourceFailed: try interrupted.receive(.sourceFailed, at: start + 10)
            default: interrupted.stop(reason, at: start + 10)
            }
            precondition(interrupted.projection.end == reason)
            let partial = try interrupted.save(captureFilesComplete: false)
            precondition(partial.reconciledTotal == nil && partial.live?.end == reason.rawValue)
        }
        print("Synthetic live entry: 24 throws, 8 rounds, \(total) points, pre-Finish screen/speech dispatch, history and timeouts passed")
    }

    static func fixtureStream(_ view: ObservationArchive.View, _ epoch: UUID) -> ObservationArchive.Stream {
        .init(id: UUID(), connectionEpoch: epoch, view: view, width: 1920, height: 1080,
            orientation: "up", mirrored: false, cameraRevision: "fixture", calibrationRevision: "fixture",
            estimatorRevision: "fixture")
    }

    static func originals(_ stream: ObservationArchive.Stream, _ scope: Matcher.Scope, _ start: Double,
                          slots: Range<Int>) -> ObservationArchive.Batch {
        let clock = ObservationArchive.Clock(id: UUID(), connectionEpoch: stream.connectionEpoch,
            sourceReferenceSeconds: start + 2, macReferenceSeconds: start, macSecondsPerSourceSecond: 1,
            uncertaintySeconds: 0.015)
        return .init(schemaVersion: 1, gameID: scope.gameID, id: UUID(), stream: stream, clocks: [clock],
            frames: slots.map {
                .init(sequence: Int64($0), captureSourceSeconds: start + 2 + Double($0) / 30,
                      sourcePTS: Int64($0), sourceTimeScale: 30, clockID: clock.id, status: .observed, joints: [])
            }, candidates: [])
    }

    static func poseClockFixture(scope: Matcher.Scope, connection: UUID, startSeconds: Double)
        -> (short: LivePoseReleaseAdapter.ViewBuffer, long: LivePoseReleaseAdapter.ViewBuffer) {
        typealias Adapter = LivePoseReleaseAdapter
        let remote = startSeconds + 2
        let image = Tap.ImageBasis(version: 1, width: 1920, height: 1080, inputOrientation: "up",
            mirrored: false, space: "mediapipe-normalized-input-xy", estimatorRevision: LivePoseStream.estimatorRevision)
        let setup = LivePoseStream.Setup(streamID: UUID(), recordingID: scope.recordingID, connectionID: connection,
            view: .side, sourceOriginSeconds: remote, sourceFramesPerSecond: 30, nativeEpoch: 6, basis: image)
        let short = Adapter.Clock(connectionID: connection, remoteMinusMacSeconds: 2, errorSeconds: 0.015,
                                  validSourceSeconds: (remote - 1)...(remote + 8.02))
        let required = CountUpLiveSession.requiredClockCoverageSeconds
        let long = Adapter.Clock(connectionID: connection, remoteMinusMacSeconds: 2, errorSeconds: 0.015,
                                 validSourceSeconds: (remote - 1)...(remote + required + 0.02))
        precondition(short.covers(mac: startSeconds, through: startSeconds + 8))
        precondition(!short.covers(mac: startSeconds, through: startSeconds + required))
        precondition(long.covers(mac: startSeconds, through: startSeconds + required))
        return (.init(scope: scope, setup: setup, clock: short)!, .init(scope: scope, setup: setup, clock: long)!)
    }

    static func fixturePoseFrame(_ setup: LivePoseStream.Setup, slot: Int, epoch: Int64? = nil) -> LivePoseStream.Frame {
        let source = setup.sourceOriginSeconds + Double(slot) * setup.period
        return .init(streamID: setup.streamID, slot: Int64(slot),
            native: .init(value: Int64(slot), scale: 30, epoch: epoch ?? setup.nativeEpoch),
            captureSeconds: source, callbackSeconds: source + 0.002,
            inferenceStartedSeconds: nil, inferenceFinishedSeconds: nil, sentSeconds: source + 0.003,
            disposition: .busySkip)
    }
}
