import Foundation

enum BoardDistanceValidation {
    struct KnownPoint {
        let imagePoint: BoardPoint
        let locationMM: BoardPoint
        let referenceUncertaintyMM: Double
    }

    struct KnownPointResidual: Equatable {
        let absoluteDistanceErrorMM: Double
        let referenceUncertaintyMM: Double

        var distanceErrorUpperBoundMM: Double {
            absoluteDistanceErrorMM + referenceUncertaintyMM
        }
    }

    enum CalibrationFailure: Error, Equatable {
        case invalidCalibration
        case invalidErrorLimit
        case missingKnownPoints
        case invalidKnownPoint(index: Int)
        case knownPointError([KnownPointResidual])
    }

    struct ValidatedCalibration {
        let revision: UUID
        let knownPointResiduals: [KnownPointResidual]
        fileprivate let map: BoardHomography
        fileprivate let bullCenter: BoardPoint
        fileprivate let scaleMM: Double
        fileprivate let distanceErrorBoundMM: Double
        fileprivate let projectionSign: FloatingPointSign

        /// Known points are independent of the fit, in image-normalized coordinates and
        /// bull-relative millimeters (right and up positive). The caller establishes a
        /// distance error bound for the calibrated area independently of the acceptance limit.
        /// That bound includes the calibration's scale and bull-center error.
        init(
            _ calibration: BoardCalibration,
            revision: UUID,
            knownPoints: [KnownPoint],
            maximumKnownPointErrorMM: Double,
            validatedDistanceErrorBoundMM: Double
        ) throws {
            let map = calibration.map
            let scaleMM = calibration.diameterMM / 2
            guard scaleMM.isFinite, scaleMM > 0, calibration.landmarks.count == BoardCalibration.labels.count,
                  calibration.landmarks.allSatisfy(BoardDistanceValidation.isImagePoint),
                  zip(calibration.landmarks, BoardHomography.anchors).allSatisfy({ landmark, anchor in
                      map.transform(landmark).map { $0.distance(anchor) <= 1e-7 } ?? false
                  }),
                  let bullCenter = map.transform(calibration.landmarks[4]),
                  BoardDistanceValidation.isOnBoard(bullCenter) else {
                throw CalibrationFailure.invalidCalibration
            }
            guard maximumKnownPointErrorMM.isFinite, maximumKnownPointErrorMM >= 0,
                  validatedDistanceErrorBoundMM.isFinite, validatedDistanceErrorBoundMM >= 0 else {
                throw CalibrationFailure.invalidErrorLimit
            }
            guard !knownPoints.isEmpty else { throw CalibrationFailure.missingKnownPoints }
            let projectionSign = BoardDistanceValidation.denominator(at: calibration.landmarks[4], in: map).sign
            let residuals = try knownPoints.enumerated().map { index, known in
                guard BoardDistanceValidation.isImagePoint(known.imagePoint),
                      !calibration.landmarks.contains(known.imagePoint),
                      BoardDistanceValidation.denominator(at: known.imagePoint, in: map).sign == projectionSign,
                      known.locationMM.finite, known.locationMM.radius.isFinite,
                      known.referenceUncertaintyMM.isFinite, known.referenceUncertaintyMM >= 0,
                      let projected = map.transform(known.imagePoint),
                      BoardDistanceValidation.isOnBoard(projected) else {
                    throw CalibrationFailure.invalidKnownPoint(index: index)
                }
                let distanceMM = projected.distance(bullCenter) * scaleMM
                let residual = KnownPointResidual(
                    absoluteDistanceErrorMM: abs(distanceMM - known.locationMM.radius),
                    referenceUncertaintyMM: known.referenceUncertaintyMM
                )
                guard residual.distanceErrorUpperBoundMM.isFinite else {
                    throw CalibrationFailure.invalidKnownPoint(index: index)
                }
                return residual
            }
            let limit = min(maximumKnownPointErrorMM, validatedDistanceErrorBoundMM)
            guard residuals.allSatisfy({ $0.distanceErrorUpperBoundMM <= limit }) else {
                throw CalibrationFailure.knownPointError(residuals)
            }
            self.revision = revision
            self.knownPointResiduals = residuals
            self.map = map
            self.bullCenter = bullCenter
            self.scaleMM = scaleMM
            self.distanceErrorBoundMM = validatedDistanceErrorBoundMM
            self.projectionSign = projectionSign
        }

        func matches(_ calibration: BoardCalibration) -> Bool {
            calibration.map.h == map.h && calibration.diameterMM / 2 == scaleMM
                && calibration.landmarks.count > 4
                && map.transform(calibration.landmarks[4]) == bullCenter
        }
    }

    enum CalibrationState {
        case active(revision: UUID)
        case boardMoved
        case expired
    }

    struct ConfirmedTip {
        let imagePoint: BoardPoint
        /// Half-widths of the localization error box in normalized image coordinates.
        let imageUncertainty: BoardPoint
        let calibrationRevision: UUID
    }

    enum Evidence {
        /// The caller has established the contact between a visible tip and the board.
        case confirmedTip(ConfirmedTip)
        case zoneCandidate(BoardCalibration.TripleBandSide)
        case scoreOnly
        case tipOccluded
        case offBoard
        case bounced
    }

    enum MissingReason: String, Codable, Equatable {
        case scoreOnly
        case tipOccluded
        case offBoard
        case bounced
        case boardMoved
        case calibrationExpired
        case calibrationUnvalidated
        case calibrationRevisionMismatch
        case invalidTipCoordinates
        case unprojectableTip
    }

    struct Measurement: Codable, Equatable {
        let calibrationRevision: UUID
        let locationMM: BoardPoint
        let distanceMM: Double
        let uncertaintyMM: Double

        var distanceIntervalMM: ClosedRange<Double> {
            max(0, distanceMM - uncertaintyMM)...(distanceMM + uncertaintyMM)
        }
    }

    enum Outcome: Equatable {
        case confirmedPoint(Measurement)
        case zoneCandidate(BoardCalibration.TripleBandSide)
        case noDistance(MissingReason)
    }

    struct Result: Equatable {
        let outcome: Outcome
        let dartsliveHomeScore: Int?
    }

    static func evaluate(
        _ evidence: Evidence,
        calibration: ValidatedCalibration?,
        state: CalibrationState,
        dartsliveHomeScore: Int?
    ) -> Result {
        let score = dartsliveHomeScore.flatMap { (0...60).contains($0) ? $0 : nil }
        let outcome: Outcome
        switch evidence {
        case .confirmedTip(let tip):
            outcome = measure(tip, calibration: calibration, state: state)
        case .zoneCandidate(let zone):
            outcome = .zoneCandidate(zone)
        case .scoreOnly:
            outcome = .noDistance(.scoreOnly)
        case .tipOccluded:
            outcome = .noDistance(.tipOccluded)
        case .offBoard:
            outcome = .noDistance(.offBoard)
        case .bounced:
            outcome = .noDistance(.bounced)
        }
        return Result(outcome: outcome, dartsliveHomeScore: score)
    }

    private static func measure(
        _ tip: ConfirmedTip, calibration: ValidatedCalibration?, state: CalibrationState
    ) -> Outcome {
        let activeRevision: UUID
        switch state {
        case .active(let revision): activeRevision = revision
        case .boardMoved: return .noDistance(.boardMoved)
        case .expired: return .noDistance(.calibrationExpired)
        }
        guard let calibration else { return .noDistance(.calibrationUnvalidated) }
        guard calibration.revision == activeRevision, tip.calibrationRevision == activeRevision else {
            return .noDistance(.calibrationRevisionMismatch)
        }

        let point = tip.imagePoint
        let error = tip.imageUncertainty
        guard isImagePoint(point), error.finite, error.x >= 0, error.y >= 0 else {
            return .noDistance(.invalidTipCoordinates)
        }
        let left = point.x - error.x
        let right = point.x + error.x
        let top = point.y - error.y
        let bottom = point.y + error.y
        let corners = [
            BoardPoint(x: left, y: top), .init(x: right, y: top),
            .init(x: right, y: bottom), .init(x: left, y: bottom)
        ]
        guard corners.allSatisfy(isImagePoint) else { return .noDistance(.invalidTipCoordinates) }

        let map = calibration.map
        guard let projected = map.transform(point) else { return .noDistance(.unprojectableTip) }
        guard isOnBoard(projected) else { return .noDistance(.offBoard) }

        // On one side of the projective horizon the box maps to a convex
        // quadrilateral, so its corner displacements bound the whole box.
        guard corners.allSatisfy({ denominator(at: $0, in: map).sign == calibration.projectionSign }) else {
            return .noDistance(.unprojectableTip)
        }
        let offsets = corners.compactMap { map.transform($0)?.distance(projected) }
        guard offsets.count == corners.count, let offset = offsets.max() else {
            return .noDistance(.unprojectableTip)
        }

        let center = calibration.bullCenter
        let scale = calibration.scaleMM
        let locationMM = BoardPoint(x: (projected.x - center.x) * scale, y: (center.y - projected.y) * scale)
        let distanceMM = locationMM.radius
        let uncertaintyMM = calibration.distanceErrorBoundMM + offset * scale
        guard locationMM.finite, (distanceMM + uncertaintyMM).isFinite else {
            return .noDistance(.unprojectableTip)
        }
        return .confirmedPoint(Measurement(
            calibrationRevision: activeRevision, locationMM: locationMM,
            distanceMM: distanceMM, uncertaintyMM: uncertaintyMM
        ))
    }

    private static func denominator(at point: BoardPoint, in map: BoardHomography) -> Double {
        map.h[6] * point.x + map.h[7] * point.y + map.h[8]
    }

    private static func isImagePoint(_ point: BoardPoint) -> Bool {
        point.finite && (0...1).contains(point.x) && (0...1).contains(point.y)
    }

    private static func isOnBoard(_ point: BoardPoint) -> Bool {
        // Allow floating-point error at the calibrated outside edge of the double ring.
        point.radius <= 1 + 1e-12
    }
}
