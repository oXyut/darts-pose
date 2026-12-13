import Foundation
import CoreGraphics

/// Consumes the same cropped board frames as the live preview. Call on one serial
/// worker and pass only board-camera frames in Mac host capture time.
struct LiveBoardImpactAdapter {
    typealias Board = BoardDistanceValidation
    typealias Matcher = ThrowEventMatcher

    struct ReviewRequest {
        let before: ImpactSlice
        let after: ImpactSlice
        let config: LiveImpactConfig
        /// Crop pixels, in the same coordinates as JevBox.BoardCrop.
        let flight: CGRect
        /// Full-image normalized points, as used by DartVisionReview.boardImage.
        let points: [BoardPoint]
    }

    enum ContactReview {
        case inconclusive
        /// Requires visible contact for this new dart and a localization error
        /// bound in full-image normalized coordinates. A box or model choice
        /// alone is insufficient.
        case visibleContact(candidateID: UUID, index: Int, imageUncertainty: BoardPoint)
    }

    struct Candidate {
        let id: UUID
        let lastFrameWithoutFlightS: Double
        let firstFrameWithFlightS: Double
        let review: ReviewRequest
        let zone: BoardCalibration.TripleBandSide?
        let calibrationRevision: UUID
        fileprivate let oldForeground: Set<Int>
        fileprivate let map: BoardHomography

        /// Bounds the first persistent optical change. Flight visibility can
        /// lag contact. Any independently established lag belongs in the
        /// caller's timing uncertainty.
        func observation(scope: Matcher.Scope, connectionID: UUID,
                         receivedAtS: Double, timingUncertaintyS: Double) -> Matcher.Observation? {
            guard timingUncertaintyS.isFinite, timingUncertaintyS >= 0 else { return nil }
            let startS = lastFrameWithoutFlightS - timingUncertaintyS
            guard startS >= 0,
                  let start = Int64(exactly: (startS * 1_000_000).rounded(.down)),
                  let end = Int64(exactly: ((firstFrameWithFlightS + timingUncertaintyS) * 1_000_000).rounded(.up)),
                  let received = Int64(exactly: (receivedAtS * 1_000_000).rounded(.down)),
                  end <= received else { return nil }
            return .init(id: id, scope: scope, connectionID: connectionID, kind: .impact,
                         capture: start...end, receivedAt: received)
        }
    }

    struct Reading {
        let boardInput: CountUpIntegration.BoardInput
        let zone: BoardCalibration.TripleBandSide?
        let dartsliveHomeScore: Int?

        var distance: Board.Result {
            Board.evaluate(boardInput.evidence, calibration: boardInput.calibration,
                           state: boardInput.state, dartsliveHomeScore: dartsliveHomeScore)
        }
    }

    private struct AlignmentProbe {
        let pixel: Int
        let quadrant: Int
        let referenceGray: Int
    }

    private struct Calibration {
        let generation = UUID()
        let setup: BoardSetupSnapshot
        let config: LiveImpactConfig
        let clear: ImpactSlice
        let validated: Board.ValidatedCalibration?
        let beganAtS: Double
        let alignment: [AlignmentProbe]

        var revision: UUID { validated?.revision ?? generation }
    }

    private var calibration: Calibration?
    private var state: Board.CalibrationState = .expired

    var activeRevision: UUID? {
        if case .active(let revision) = state { return revision }
        return nil
    }
    private var usedRevisions: Set<UUID> = []
    private var candidateIDs: [Double: UUID] = [:]
    private var invalidatedThroughS = -Double.infinity

    /// Install an empty-board reference and its corresponding calibration.
    /// The return value configures the board feed's crop for this generation.
    /// Supplying only the setup enables candidate detection and zone evidence.
    mutating func install(_ setup: BoardSetupSnapshot, emptyBoard: ImpactSlice,
                          validated: Board.ValidatedCalibration?, at captureS: Double) -> LiveImpactConfig? {
        guard captureS.isFinite, emptyBoard.t.isFinite, emptyBoard.t >= 0,
              emptyBoard.t <= captureS, emptyBoard.t > invalidatedThroughS,
              calibration.map({ emptyBoard.t > $0.beganAtS }) ?? true,
              let config = LiveImpactConfig(setup, tipMode: true),
              emptyBoard.pixels.count == config.w * config.h * 4 else { return nil }
        if let validated {
            guard validated.matches(setup.calibration), usedRevisions.insert(validated.revision).inserted else { return nil }
        }
        let installed = Calibration(setup: setup, config: config, clear: emptyBoard,
                                    validated: validated, beganAtS: captureS,
                                    alignment: Self.alignmentProbes(emptyBoard, config: config))
        calibration = installed
        state = .active(revision: installed.revision)
        candidateIDs.removeAll()
        return config
    }

    /// Use the capture time of the board change or pickup. A fresh reference
    /// captured after the invalidation and a fresh validation revision are required.
    mutating func boardMoved(at captureS: Double) { invalidate(.boardMoved, at: captureS) }
    mutating func beganRetrieval(at captureS: Double) { invalidate(.expired, at: captureS) }

    /// Checks a board frame against the fixed empty-board reference. Invoke also
    /// between throws when the capture owner has a usable view of the board.
    mutating func observeAlignment(_ frame: ImpactSlice) {
        guard let calibration, frame.t.isFinite, frame.t >= calibration.beganAtS,
              frame.gray.count == calibration.config.board.count,
              !Self.alignmentHolds(frame, probes: calibration.alignment) else { return }
        boardMoved(at: frame.t)
    }

    /// The search range comes from independent board capture or a release estimate.
    /// Pass context from about 0.3 s before the range to 0.6 s afterward.
    mutating func inspect(_ frames: [ImpactSlice], search: ClosedRange<Double>) -> Candidate? {
        guard let calibration, search.lowerBound.isFinite, search.upperBound.isFinite,
              search.lowerBound >= calibration.beganAtS,
              search.upperBound - search.lowerBound <= 1 else { return nil }
        let config = calibration.config
        let context = frames.filter {
            $0.t >= calibration.beganAtS && $0.t >= search.lowerBound - 0.32 && $0.t <= search.upperBound + 0.62
        }
        guard context.allSatisfy({ $0.gray.count == config.board.count && $0.pixels.count == config.board.count * 4 }),
              zip(context, context.dropFirst()).allSatisfy({ $0.t < $1.t }),
              let before = LiveImpactEstimator.framesNear(context.filter { $0.t < search.lowerBound },
                                                          start: search.lowerBound - 0.23),
              let after = LiveImpactEstimator.framesNear(context.filter { $0.t > search.upperBound },
                                                         start: search.upperBound + 0.075),
              let settled = LiveImpactEstimator.framesNear(context, start: search.upperBound + 0.34) else { return nil }

        for frame in context.prefix(while: { $0.t <= settled[4].t }) {
            guard Self.alignmentHolds(frame, probes: calibration.alignment) else {
                boardMoved(at: frame.t)
                return nil
            }
        }

        guard let flight = LiveImpactEstimator.limeFlight(before: before, after: after, settled: settled, config: config),
              flight.hasSingleCluster(width: config.w),
              let transition = Self.onset(of: flight, in: context, search: search, settledAt: settled[4].t) else { return nil }
        let local = LiveImpactEstimator.flightSearchBox(flight.box, config: config)
        let evidence = LiveImpactEstimator.tipEvidence([(before, after), (before, settled)],
                                                       clear: calibration.clear, config: config, searchBox: local)
        let pointsForZone = evidence.candidates + (evidence.stable.map { [$0] } ?? [])
        let points = pointsForZone.reduce(into: [BoardPoint]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        let id = candidateIDs[transition.current] ?? UUID()
        candidateIDs[transition.current] = id
        return Candidate(id: id, lastFrameWithoutFlightS: transition.previous, firstFrameWithFlightS: transition.current,
                         review: .init(before: before[2], after: settled[2], config: config, flight: flight.box, points: points),
                         zone: calibration.setup.calibration.tripleBandSide(for: pointsForZone),
                         calibrationRevision: calibration.revision,
                         oldForeground: points.isEmpty ? [] : Self.oldForeground(
                            before, clear: calibration.clear, probes: calibration.alignment),
                         map: calibration.setup.calibration.map)
    }

    /// Read again after any delayed review, before passing the input to the
    /// integrator. A result already committed by the caller belongs to its capture.
    func reading(_ candidate: Candidate?, review: ContactReview = .inconclusive,
                 dartsliveHomeScore: Int?) -> Reading {
        let evidence: Board.Evidence
        let active = calibration
        if let candidate {
            let fallback = candidate.zone.map(Board.Evidence.zoneCandidate) ?? .tipOccluded
            switch review {
            case let .visibleContact(id, index, uncertainty)
                where id == candidate.id && candidate.review.points.indices.contains(index):
                let point = candidate.review.points[index]
                let config = candidate.review.config
                if !uncertainty.finite || uncertainty.x < 0 || uncertainty.y < 0 {
                    evidence = fallback
                } else {
                    let bounded = BoardPoint(x: max(uncertainty.x, 0.5 / Double(config.width)),
                                             y: max(uncertainty.y, 0.5 / Double(config.height)))
                    if !Self.supportsContact(point, uncertainty: bounded, candidate: candidate) {
                        evidence = fallback
                    } else {
                        evidence = .confirmedTip(.init(imagePoint: point, imageUncertainty: bounded,
                                                       calibrationRevision: candidate.calibrationRevision))
                    }
                }
            default:
                evidence = fallback
            }
        } else {
            evidence = .scoreOnly
        }
        let score = dartsliveHomeScore.flatMap { (0...60).contains($0) ? $0 : nil }
        return .init(boardInput: .init(evidence: evidence, calibration: active?.validated, state: state),
                     zone: candidate?.zone, dartsliveHomeScore: score)
    }

    private mutating func invalidate(_ reason: Board.CalibrationState, at captureS: Double) {
        guard captureS.isFinite, captureS >= 0, captureS >= invalidatedThroughS,
              calibration.map({ captureS >= $0.beganAtS }) ?? true else { return }
        state = reason
        invalidatedThroughS = captureS
        calibration = nil
        candidateIDs.removeAll()
    }

    private static func onset(of flight: LiveImpactEstimator.LimeFlight, in frames: [ImpactSlice],
                              search: ClosedRange<Double>, settledAt: Double) -> (previous: Double, current: Double)? {
        let context = frames.prefix { $0.t <= settledAt }
        let visible = context.map(flight.isVisible)
        guard let first = visible.firstIndex(of: true), first >= 3, first + 3 < visible.count,
              search.contains(context[first].t), visible[first...].allSatisfy({ $0 }) else { return nil }
        let neighbors = context[(first - 3)...(first + 3)]
        guard zip(neighbors, neighbors.dropFirst()).allSatisfy({ $1.t - $0.t <= 0.09 }) else { return nil }
        return (context[first - 1].t, context[first].t)
    }

    private static func alignmentProbes(_ clear: ImpactSlice, config: LiveImpactConfig) -> [AlignmentProbe] {
        let step = max(2, min(config.w, config.h) / 56)
        var probes: [AlignmentProbe] = []
        for y in stride(from: 0, to: config.h, by: step) {
            for x in stride(from: 0, to: config.w, by: step) {
                let i = y * config.w + x
                guard config.board[i] else { continue }
                let quadrant = (x < config.w / 2 ? 0 : 1) + (y < config.h / 2 ? 0 : 2)
                let referenceGray = gray(clear.pixels, pixel: i)
                probes.append(.init(pixel: i, quadrant: quadrant, referenceGray: referenceGray))
            }
        }
        return probes
    }

    private static func gray(_ rgba: [UInt8], pixel: Int) -> Int {
        let i = pixel * 4
        return (54 * Int(rgba[i]) + 183 * Int(rgba[i + 1]) + 19 * Int(rgba[i + 2])) / 256
    }

    private static func alignmentHolds(_ frame: ImpactSlice, probes: [AlignmentProbe]) -> Bool {
        let shifts = probes.map { Int(frame.gray[$0.pixel]) - $0.referenceGray }
        guard !shifts.isEmpty else { return false }
        let brightness = shifts.sorted()[shifts.count / 2]
        var total = [0, 0, 0, 0]
        var changed = total
        for (probe, shift) in zip(probes, shifts) {
            total[probe.quadrant] += 1
            if abs(shift - brightness) > 24 { changed[probe.quadrant] += 1 }
        }
        // Widespread residuals invalidate the reference, including cases where
        // the board is obscured and the cause of the change cannot be resolved.
        let changedQuadrants = zip(changed, total).count { $1 > 0 && $0 * 5 >= $1 }
        return changedQuadrants < 2
    }

    private static func oldForeground(_ before: [ImpactSlice], clear: ImpactSlice,
                                      probes: [AlignmentProbe]) -> Set<Int> {
        let offsets = (0..<3).map { channel in
            let ranks = probes.map { probe in
                let i = probe.pixel * 4 + channel
                return Int(before[2].pixels[i]) - Int(clear.pixels[i])
            }.sorted()
            return ranks[ranks.count / 2]
        }
        let area = 0..<(clear.pixels.count / 4)
        return Set(area.filter { pixel in
            before.count { sample in
                (0..<3).contains { channel in
                    let i = pixel * 4 + channel
                    return abs(Int(sample.pixels[i]) - Int(clear.pixels[i]) - offsets[channel]) > 24
                }
            } >= 3
        })
    }

    private static func supportsContact(_ point: BoardPoint, uncertainty: BoardPoint, candidate: Candidate) -> Bool {
        let config = candidate.review.config
        let imageBounds = [point.x - uncertainty.x, point.x + uncertainty.x, point.y - uncertainty.y, point.y + uncertainty.y]
        guard imageBounds.allSatisfy({ (0...1).contains($0) }) else { return false }

        let crop = config.crop
        let left = (imageBounds[0] * Double(config.width) - crop.minX) * Double(config.w) / crop.width
        let right = (imageBounds[1] * Double(config.width) - crop.minX) * Double(config.w) / crop.width
        let top = (imageBounds[2] * Double(config.height) - crop.minY) * Double(config.h) / crop.height
        let bottom = (imageBounds[3] * Double(config.height) - crop.minY) * Double(config.h) / crop.height
        guard left >= 0, top >= 0, right < Double(config.w), bottom < Double(config.h) else { return false }
        for x in [imageBounds[0], imageBounds[1]] {
            for y in [imageBounds[2], imageBounds[3]] {
                guard let radius = candidate.map.transform(.init(x: x, y: y))?.radius, radius <= 1 else { return false }
            }
        }
        return !candidate.oldForeground.contains { i in
            let x = Double(i % config.w) + 0.5, y = Double(i / config.w) + 0.5
            return (left - 2...right + 2).contains(x) && (top - 2...bottom + 2).contains(y)
        }
    }
}
