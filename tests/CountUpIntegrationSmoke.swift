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
        let scope = Matcher.Scope(gameID: session.gameID, recordingID: session.recordingID)
        let id = UUID()
        let boardEpoch = UUID(), frontEpoch = UUID(), sideEpoch = UUID()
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
