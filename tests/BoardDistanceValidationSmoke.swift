import Foundation

@main enum BoardDistanceValidationSmoke {
    typealias Validation = BoardDistanceValidation

    private static let revision = UUID(uuidString: "00000000-0000-0000-0000-000000000026")!
    private static let nextRevision = UUID(uuidString: "00000000-0000-0000-0000-000000000027")!
    private static let bull = BoardPoint(x: 0.012, y: -0.009)
    private static let zero = BoardPoint(x: 0, y: 0)
    private static let ringRadii = [0.050, 0.105, 0.565, 0.625, 0.940]
    private static let radiusMM = 170.0

    static func main() throws {
        try checkObliqueMeasurements()
        try checkUncertainty()
        try checkEvidenceAndRevision()
        try checkBoundariesAndInvalidCoordinates()
        try checkIndependentValidation()
        print("BoardDistanceValidationSmoke: five groups passed")
    }

    private static func oblique(_ x: Double, _ y: Double) -> BoardPoint {
        let w = 1 + 0.18 * x - 0.14 * y
        return BoardPoint(x: (0.48 + 0.32 * x + 0.055 * y) / w,
                          y: (0.49 - 0.025 * x + 0.31 * y) / w)
    }

    private static func makeCalibration(_ project: (Double, Double) -> BoardPoint) throws -> BoardCalibration {
        let landmarks = [project(0, -1), project(1, 0), project(0, 1), project(-1, 0), project(bull.x, bull.y)]
            + ringRadii.map { project($0, 0) }
        return try BoardCalibration(points: landmarks, diameterMM: 2 * radiusMM)
    }

    private static func knownPoints(
        _ project: (Double, Double) -> BoardPoint, referenceUncertaintyMM: Double = 0.5
    ) -> [Validation.KnownPoint] {
        let positions = [BoardPoint(x: 30, y: 40), .init(x: -48, y: 64), .init(x: 72, y: -96)]
        return positions.map {
            .init(imagePoint: project(bull.x + $0.x / radiusMM, bull.y - $0.y / radiusMM),
                  locationMM: $0, referenceUncertaintyMM: referenceUncertaintyMM)
        }
    }

    private static func validated(
        _ project: (Double, Double) -> BoardPoint = oblique, revision: UUID = revision
    ) throws -> Validation.ValidatedCalibration {
        try .init(makeCalibration(project), revision: revision, knownPoints: knownPoints(project),
                  maximumKnownPointErrorMM: 10, validatedDistanceErrorBoundMM: 2)
    }

    private static func evaluate(
        _ point: BoardPoint, uncertainty: BoardPoint = zero, tipRevision: UUID = revision,
        calibration: Validation.ValidatedCalibration?, state: Validation.CalibrationState = .active(revision: revision),
        score: Int? = nil
    ) -> Validation.Result {
        Validation.evaluate(.confirmedTip(.init(imagePoint: point, imageUncertainty: uncertainty,
                                                calibrationRevision: tipRevision)),
                            calibration: calibration, state: state, dartsliveHomeScore: score)
    }

    private static func measurement(_ outcome: Validation.Outcome) -> Validation.Measurement {
        guard case .confirmedPoint(let value) = outcome else { fatalError("Expected a confirmed point: \(outcome)") }
        return value
    }

    private static func assertNear(_ actual: Double, _ expected: Double, line: UInt = #line) {
        precondition(abs(actual - expected) < 1e-8, "Line \(line): \(actual) != \(expected)")
    }

    private static func checkObliqueMeasurements() throws {
        let calibration = try validated()
        precondition(calibration.knownPointResiduals.count == 3)
        for residual in calibration.knownPointResiduals {
            assertNear(residual.absoluteDistanceErrorMM, 0)
            assertNear(residual.referenceUncertaintyMM, 0.5)
        }

        let position = BoardPoint(x: -36, y: 48)
        let point = oblique(bull.x + position.x / radiusMM, bull.y - position.y / radiusMM)
        let result = evaluate(point, calibration: calibration, score: 0)
        precondition(result.dartsliveHomeScore == 0)
        let value = measurement(result.outcome)
        precondition(value.calibrationRevision == revision)
        assertNear(value.locationMM.x, -36)
        assertNear(value.locationMM.y, 48)
        assertNear(value.distanceMM, 60)
        assertNear(value.uncertaintyMM, 2)
        assertNear(value.distanceIntervalMM.lowerBound, 58)
        assertNear(value.distanceIntervalMM.upperBound, 62)

        let center = evaluate(oblique(bull.x, bull.y), calibration: calibration)
        precondition(center.dartsliveHomeScore == nil)
        let bullValue = measurement(center.outcome)
        assertNear(bullValue.distanceMM, 0)
        assertNear(bullValue.distanceIntervalMM.lowerBound, 0)
        assertNear(bullValue.distanceIntervalMM.upperBound, 2)
    }

    private static func checkUncertainty() throws {
        func affine(_ x: Double, _ y: Double) -> BoardPoint {
            BoardPoint(x: 0.50 + 0.32 * x, y: 0.50 + 0.25 * y)
        }
        let calibration = try validated(affine)
        let value = measurement(evaluate(affine(bull.x, bull.y), uncertainty: .init(x: 0.0032, y: 0.005),
                                         calibration: calibration).outcome)
        assertNear(value.uncertaintyMM, 2 + hypot(1.7, 3.4))

        let slant = try validated()
        let nominal = oblique(0.45, -0.35)
        let box = BoardPoint(x: 0.007, y: 0.009)
        let measured = measurement(evaluate(nominal, uncertainty: box, calibration: slant).outcome)
        precondition(measured.uncertaintyMM > 2)
        var pointsInBox = 0
        for i in 41...49 {
            for j in -39 ... -31 {
                let x = Double(i) / 100, y = Double(j) / 100
                let point = oblique(x, y)
                if abs(point.x - nominal.x) <= box.x && abs(point.y - nominal.y) <= box.y {
                    pointsInBox += 1
                    let trueDistance = hypot(x - bull.x, y - bull.y) * radiusMM
                    precondition(measured.distanceIntervalMM.contains(trueDistance - 2))
                    precondition(measured.distanceIntervalMM.contains(trueDistance + 2))
                }
            }
        }
        precondition(pointsInBox > 20)
    }

    private static func checkEvidenceAndRevision() throws {
        let oldCalibration = try validated()
        func shifted(_ x: Double, _ y: Double) -> BoardPoint {
            let point = oblique(x, y)
            return BoardPoint(x: point.x + 0.06, y: point.y + 0.04)
        }
        let newCalibration = try validated(shifted, revision: nextRevision)
        let point = oblique(0.52, 0.13)
        for (evidence, expected) in [
            (Validation.Evidence.zoneCandidate(.inside), Validation.Outcome.zoneCandidate(.inside)),
            (.tipOccluded, .noDistance(.tipOccluded)),
            (.offBoard, .noDistance(.offBoard)),
            (.bounced, .noDistance(.bounced)),
            (.scoreOnly, .noDistance(.scoreOnly))
        ] {
            let result = Validation.evaluate(evidence, calibration: oldCalibration, state: .active(revision: revision),
                                             dartsliveHomeScore: 60)
            precondition(result.outcome == expected && result.dartsliveHomeScore == 60)
        }
        let moved = evaluate(point, calibration: oldCalibration, state: .boardMoved, score: 17)
        precondition(moved.outcome == .noDistance(.boardMoved) && moved.dartsliveHomeScore == 17)
        precondition(evaluate(point, calibration: oldCalibration, state: .expired).outcome == .noDistance(.calibrationExpired))
        precondition(evaluate(point, calibration: nil).outcome == .noDistance(.calibrationUnvalidated))
        let activeNew: Validation.CalibrationState = .active(revision: nextRevision)
        precondition(evaluate(point, calibration: oldCalibration, state: activeNew).outcome == .noDistance(.calibrationRevisionMismatch))
        precondition(evaluate(point, calibration: newCalibration, state: activeNew).outcome == .noDistance(.calibrationRevisionMismatch))
        let current = evaluate(shifted(0.52, 0.13), tipRevision: nextRevision,
                               calibration: newCalibration, state: activeNew, score: 61)
        let distance = measurement(current.outcome)
        precondition(distance.calibrationRevision == nextRevision && current.dartsliveHomeScore == nil)
        assertNear(distance.distanceMM, hypot(0.52 - bull.x, 0.13 - bull.y) * radiusMM)
    }

    private static func checkBoundariesAndInvalidCoordinates() throws {
        let calibration = try validated()
        let legacy = try makeCalibration(oblique)
        let onTripleWire = oblique(ringRadii[2], 0)
        let landing = try legacy.measure(onTripleWire)
        precondition(landing.estimatedPoints == nil)
        let edgeScore = evaluate(onTripleWire, calibration: calibration, score: 18)
        precondition(edgeScore.dartsliveHomeScore == 18)
        assertNear(measurement(edgeScore.outcome).distanceMM, hypot(ringRadii[2] - bull.x, bull.y) * radiusMM)

        let outerEdge = evaluate(oblique(1, 0), calibration: calibration)
        assertNear(measurement(outerEdge.outcome).distanceMM, hypot(1 - bull.x, bull.y) * radiusMM)
        precondition(evaluate(oblique(1.001, 0), calibration: calibration).outcome == .noDistance(.offBoard))

        let valid = oblique(0, 0)
        for invalid in [BoardPoint(x: .nan, y: 0.4), .init(x: 0.4, y: .infinity), .init(x: -0.01, y: 0.5),
                        .init(x: 0.7, y: 1.01)] {
            precondition(evaluate(invalid, calibration: calibration).outcome == .noDistance(.invalidTipCoordinates))
        }
        for error in [BoardPoint(x: -.ulpOfOne, y: 0), .init(x: 0, y: .nan), .init(x: 1, y: 0)] {
            precondition(evaluate(valid, uncertainty: error, calibration: calibration).outcome == .noDistance(.invalidTipCoordinates))
        }

        func strongPerspective(_ x: Double, _ y: Double) -> BoardPoint {
            let w = 1 + 0.7 * x
            return BoardPoint(x: 0.49 + 0.105 * x / w, y: 0.50 + 0.15 * y / w)
        }
        let obliqueCalibration = try validated(strongPerspective)
        let horizon = BoardPoint(x: 0.64, y: 0.50)
        precondition(evaluate(horizon, calibration: obliqueCalibration).outcome == .noDistance(.unprojectableTip))
        let crossingHorizon = evaluate(strongPerspective(0, 0), uncertainty: .init(x: 0.16, y: 0.01),
                                       calibration: obliqueCalibration)
        precondition(crossingHorizon.outcome == .noDistance(.unprojectableTip))
    }

    private static func checkIndependentValidation() throws {
        let calibration = try makeCalibration(oblique)
        func verify(_ known: [Validation.KnownPoint], bound: Double = 2) throws -> Validation.ValidatedCalibration {
            try .init(calibration, revision: revision, knownPoints: known,
                      maximumKnownPointErrorMM: 10, validatedDistanceErrorBoundMM: bound)
        }
        let known = knownPoints(oblique)
        do {
            _ = try verify([])
            fatalError("Accepted absent independent reference")
        } catch Validation.CalibrationFailure.missingKnownPoints {}
        do {
            _ = try verify(known, bound: .nan)
            fatalError("Accepted a non-finite bound")
        } catch Validation.CalibrationFailure.invalidErrorLimit {}
        let reused = Validation.KnownPoint(imagePoint: calibration.landmarks[4], locationMM: zero,
                                           referenceUncertaintyMM: 0)
        do {
            _ = try verify([known[0], reused])
            fatalError("Accepted a point used by calibration")
        } catch Validation.CalibrationFailure.invalidKnownPoint(let index) {
            precondition(index == 1)
        }

        let paddedReference = Validation.KnownPoint(imagePoint: known[0].imagePoint,
                                                    locationMM: .init(x: 36, y: 48), referenceUncertaintyMM: 0.25)
        do {
            _ = try verify([paddedReference, known[1]], bound: 20)
            fatalError("Accepted an error above the acceptance limit")
        } catch Validation.CalibrationFailure.knownPointError(let residuals) {
            precondition(residuals.count == 2)
            assertNear(residuals[0].absoluteDistanceErrorMM, 10)
            assertNear(residuals[0].distanceErrorUpperBoundMM, 10.25)
            assertNear(residuals[1].distanceErrorUpperBoundMM, 0.5)
        }

        let weakReference = knownPoints(oblique, referenceUncertaintyMM: 3)
        do {
            _ = try verify(weakReference)
            fatalError("Accepted an unsupported calibration bound")
        } catch Validation.CalibrationFailure.knownPointError(let residuals) {
            precondition(residuals.allSatisfy { $0.distanceErrorUpperBoundMM > 2 })
        }
    }
}
