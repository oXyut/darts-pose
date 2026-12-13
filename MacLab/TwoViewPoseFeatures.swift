import Foundation

/// Computes projected throwing-arm features for an externally associated throw and window.
enum TwoViewPoseFeatures {
    enum ViewRole { case front, side }
    enum ThrowingArm {
        case left, right

        fileprivate var indices: [Int] {
            switch self {
            case .left: return [11, 13, 15]
            case .right: return [12, 14, 16]
            }
        }
    }

    enum RasterRotation { case up, clockwise90, upsideDown, counterclockwise90 }

    struct Raster {
        let imageBasis: CaptureObservationTap.ImageBasis
        /// Rotation from estimator raster axes to upright axes.
        let rotationToUpright: RasterRotation

        fileprivate func upwardDifference(shoulder: CaptureObservationTap.Point,
                                          elbow: CaptureObservationTap.Point) -> Double {
            let dx = (Double(elbow.x) - Double(shoulder.x)) * Double(imageBasis.width)
            let dy = (Double(elbow.y) - Double(shoulder.y)) * Double(imageBasis.height)
            switch rotationToUpright {
            case .up: return -dy
            case .clockwise90: return -dx
            case .upsideDown: return dy
            case .counterclockwise90: return dx
            }
        }
    }

    struct Window {
        /// Half-open interval on the converted capture clock.
        let startSeconds: Double
        let endSeconds: Double
        /// Inclusive deadline on the same Mac clock as arrivalSeconds.
        let displayDeadlineSeconds: Double
    }

    struct Schedule {
        /// A capture-side slot origin and period, converted to the Mac clock.
        let referenceSeconds: Double
        let periodSeconds: Double
    }

    struct Observation {
        let throwID: UUID
        let connectionEpoch: UUID
        let sequence: Int64
        /// Preserves source PTS and its time scale/epoch, plus the frame's actual raster.
        let source: CaptureObservationTap.Stamp
        /// Converted source capture time; for a known physical drop, its source slot time.
        let convertedCaptureSeconds: Double?
        /// Used for the display deadline only.
        let arrivalSeconds: Double
        let disposition: CaptureObservationTap.Disposition
    }

    struct ViewInput {
        let role: ViewRole
        let connectionEpoch: UUID
        let schedule: Schedule
        let raster: Raster
        /// Independently measured in preparation on the front view's stated raster.
        let preparationUpperArmPixels: Double?
        let observations: [Observation]
    }

    enum Issue: Error, Equatable {
        case missing, notCaptured, late, estimatorFailed, noBody, skipped, indeterminate
        case missingJoint, cropped, lowConfidence, invalidLandmarks, rasterMismatch
        case missingPreparationLength
    }

    enum Feature: Equatable {
        case frontRelativeElbowHeight(Double)
        case sideProjectedElbowDegrees(Double)
    }

    struct Slot {
        let expectedSeconds: Double
        let observation: Observation?
        let result: Result<Feature, Issue>
    }

    struct WindowQuality {
        let slots: [Slot]
        let validCount: Int
        let maxGapSeconds: Double
        let maxAllowedGapSeconds: Double
        let passes: Bool

        var expectedCount: Int { slots.count }
        var validFraction: Double { expectedCount == 0 ? 0 : Double(validCount) / Double(expectedCount) }
    }

    struct ViewResult {
        let role: ViewRole
        let connectionEpoch: UUID
        let quality: WindowQuality
        let feature: Feature?
        let wrongThrowCount: Int
        let wrongEpochCount: Int
        let unusableTimestampCount: Int
    }

    enum Availability { case both, frontOnly, sideOnly, neither }

    struct Evaluation {
        let front: ViewResult?
        let side: ViewResult?

        var availability: Availability {
            switch (front?.feature, side?.feature) {
            case (.some, .some): return .both
            case (.some, .none): return .frontOnly
            case (.none, .some): return .sideOnly
            case (.none, .none): return .neither
            }
        }
    }

    enum InvalidInput: Error, Equatable { case window, schedule, viewRole }

    static func evaluate(_ window: Window, throwID: UUID, arm: ThrowingArm,
                         front: ViewInput?, side: ViewInput?) throws -> Evaluation {
        guard window.startSeconds.isFinite, window.endSeconds.isFinite,
              window.displayDeadlineSeconds.isFinite,
              window.startSeconds < window.endSeconds, window.endSeconds <= window.displayDeadlineSeconds,
              (window.endSeconds - window.startSeconds).isFinite else { throw InvalidInput.window }
        guard (front == nil || front?.role == .front), (side == nil || side?.role == .side) else {
            throw InvalidInput.viewRole
        }
        return try .init(front: front.map { try evaluateView($0, window, throwID, arm) },
                         side: side.map { try evaluateView($0, window, throwID, arm) })
    }

    struct RangeEvaluation {
        let value: Double
        let verifiedBounds: ClosedRange<Double>?
        let validSamples: Int
        let expectedSamples: Int
    }

    /// Check every change in frame or expected-slot membership as the release moves.
    /// Between changes the median is constant and only the gaps at the window edges vary.
    static func evaluateRange(_ input: ViewInput, throwID: UUID, arm: ThrowingArm,
                              releaseSeconds: ClosedRange<Double>, relativeClockErrorSeconds: Double,
                              deadline: Double, featureError: Double?) throws -> RangeEvaluation? {
        let lo = releaseSeconds.lowerBound - relativeClockErrorSeconds
        let hi = releaseSeconds.upperBound + relativeClockErrorSeconds
        guard lo.isFinite, hi.isFinite, relativeClockErrorSeconds >= 0, lo >= 0.3,
              hi - lo < 0.25, hi - 0.05 <= deadline else { return nil }
        let period = input.schedule.periodSeconds
        let origin = input.schedule.referenceSeconds
        let tolerance = 4 * max(origin.ulp, lo.ulp, hi.ulp)
        guard period.isFinite, origin.isFinite, period > tolerance else { throw InvalidInput.schedule }

        var changes: Set<Double> = [lo, hi]
        func record(_ time: Double) {
            guard (lo...hi).contains(time) else { return }
            changes.insert(time)
            if time > lo { changes.insert(time.nextDown) }
            if time < hi { changes.insert(time.nextUp) }
        }
        for offset in [0.30, 0.05] {
            let start = ((lo - origin - offset) / period).rounded(.down) - 1
            let end = ((hi - origin - offset) / period).rounded(.up) + 1
            guard end - start <= 1_000, let first = Int64(exactly: start), let last = Int64(exactly: end) else {
                throw InvalidInput.schedule
            }
            for slot in first...last {
                let shift = origin.addingProduct(Double(slot), period) + offset
                for adjustment in [-2 * tolerance, -tolerance, 0, tolerance, 2 * tolerance] {
                    record(shift + adjustment)
                }
            }
            for frame in input.observations where frame.throwID == throwID && frame.connectionEpoch == input.connectionEpoch {
                if let capture = frame.convertedCaptureSeconds { record(capture + offset) }
            }
        }
        let edges = changes.sorted()
        let midpoints = zip(edges, edges.dropFirst()).map { $0 + ($1 - $0) / 2 }
        var medians: [Double] = []
        var valid = Int.max
        var expected = 0
        let nominal = releaseSeconds.lowerBound + (releaseSeconds.upperBound - releaseSeconds.lowerBound) / 2
        var nominalValue: Double?
        for release in edges + midpoints + [nominal] {
            let window = Window(startSeconds: release - 0.3, endSeconds: release - 0.05, displayDeadlineSeconds: deadline)
            let result = try evaluateView(input, window, throwID, arm)
            let value: Double
            switch result.feature {
            case .frontRelativeElbowHeight(let feature)?, .sideProjectedElbowDegrees(let feature)?: value = feature
            case nil: return nil
            }
            medians.append(value)
            if release == nominal { nominalValue = value }
            valid = min(valid, result.quality.validCount)
            expected = max(expected, result.quality.expectedCount)
        }
        guard let value = nominalValue, let minimum = medians.min(), let maximum = medians.max() else { return nil }
        var bounds: ClosedRange<Double>?
        if let featureError, featureError.isFinite, featureError >= 0 {
            let lower = minimum - featureError
            let upper = maximum + featureError
            if lower.isFinite, upper.isFinite {
                bounds = input.role == .side ? max(0, lower)...min(180, upper) : lower...upper
            }
        }
        return .init(value: value, verifiedBounds: bounds, validSamples: valid, expectedSamples: expected)
    }

    private struct Candidate {
        let observation: Observation
        let time: Double
        let distance: Double
        let index: Int64
        let late: Bool

        static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.late != rhs.late { return !lhs.late }
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.time != rhs.time { return lhs.time < rhs.time }
            if lhs.observation.sequence != rhs.observation.sequence {
                return lhs.observation.sequence < rhs.observation.sequence
            }
            return lhs.observation.arrivalSeconds < rhs.observation.arrivalSeconds
        }
    }

    /// Canonicalizes equivalent PTS representations such as 25/50 and 50/100.
    private struct SourcePTS: Hashable {
        let value: Int64
        let scale: Int64
        let epoch: Int64

        init(_ time: CaptureObservationTap.NativeTime) {
            let denominator = Int64(time.scale)
            var divisor = denominator
            var remainder = abs(time.value % denominator)
            while remainder != 0 {
                (divisor, remainder) = (remainder, divisor % remainder)
            }
            value = time.value / divisor
            scale = denominator / divisor
            epoch = time.epoch
        }
    }

    private static func evaluateView(_ input: ViewInput, _ window: Window, _ throwID: UUID,
                                     _ arm: ThrowingArm) throws -> ViewResult {
        let schedule = input.schedule
        let period = schedule.periodSeconds
        let reference = schedule.referenceSeconds
        guard reference.isFinite, period.isFinite, period > 0 else { throw InvalidInput.schedule }
        let tolerance = 4 * max(reference.ulp, window.startSeconds.ulp, window.endSeconds.ulp)
        guard period > tolerance else { throw InvalidInput.schedule }

        func startIndex(at time: Double) -> Double {
            let index = (time - reference) / period
            let nearest = index.rounded()
            return abs(index - nearest) <= tolerance / period ? nearest : index.rounded(.up)
        }

        let first = startIndex(at: window.startSeconds)
        let end = startIndex(at: window.endSeconds)
        // Reject an unrepresentable or oversized grid before iterating it.
        guard (0...1_000).contains(end - first),
              let firstIndex = Int64(exactly: first), let endIndex = Int64(exactly: end) else {
            throw InvalidInput.schedule
        }
        let indices = firstIndex..<endIndex
        func slotTime(_ index: Int64) -> Double {
            reference.addingProduct(Double(index), period)
        }

        var candidates: [Candidate] = []
        var wrongThrow = 0
        var wrongEpoch = 0
        var unusableTimestamp = 0
        for observation in input.observations {
            guard observation.throwID == throwID else { wrongThrow += 1; continue }
            guard observation.connectionEpoch == input.connectionEpoch else { wrongEpoch += 1; continue }
            guard let time = observation.convertedCaptureSeconds, time.isFinite,
                  observation.sequence >= 0, observation.arrivalSeconds.isFinite else {
                unusableTimestamp += 1
                continue
            }
            // The scheduled time may be the only source evidence for a physical drop.
            if (observation.source.native?.scale ?? 0) <= 0, observation.disposition != .physicalDrop {
                unusableTimestamp += 1
                continue
            }
            guard window.startSeconds <= time, time < window.endSeconds, !indices.isEmpty else { continue }

            // Pick the nearest in-window slot. An exact midpoint goes to the lower index.
            let ideal = (time - reference) / period
            let lower = ideal.rounded(.down)
            let nearest = ideal - lower > 0.5 + tolerance / period ? lower + 1 : lower
            let bounded = min(max(nearest, first), end - 1)
            guard let index = Int64(exactly: bounded) else { throw InvalidInput.schedule }
            let distance = abs(time - slotTime(index))
            guard distance <= period / 2 + tolerance else { continue }
            candidates.append(.init(observation: observation, time: time, distance: distance,
                                    index: index, late: observation.arrivalSeconds > window.displayDeadlineSeconds))
        }

        var bySlot: [Int64: Candidate] = [:]
        var sequences: Set<Int64> = []
        var sourceTimes: Set<SourcePTS> = []
        for candidate in candidates.sorted(by: Candidate.precedes) {
            let observation = candidate.observation
            // Register each source identity even if a closer frame already occupies its slot.
            guard sequences.insert(observation.sequence).inserted else { continue }
            if let pts = observation.source.native, pts.scale > 0 {
                guard sourceTimes.insert(SourcePTS(pts)).inserted else { continue }
            }
            if bySlot[candidate.index] == nil { bySlot[candidate.index] = candidate }
        }

        var values: [Double] = []
        var validTimes: [Double] = []
        let slots = indices.map { index -> Slot in
            let expected = slotTime(index)
            guard let candidate = bySlot[index] else {
                return .init(expectedSeconds: expected, observation: nil, result: .failure(.missing))
            }
            let result: Result<Feature, Issue>
            if candidate.late {
                result = .failure(.late)
            } else {
                result = measure(candidate.observation, input, arm)
            }
            switch result {
            case let .success(.frontRelativeElbowHeight(value)), let .success(.sideProjectedElbowDegrees(value)):
                values.append(value)
                validTimes.append(candidate.time)
            case .failure: break
            }
            return .init(expectedSeconds: expected, observation: candidate.observation, result: result)
        }

        let times = [window.startSeconds] + validTimes.sorted() + [window.endSeconds]
        let maxGap = zip(times, times.dropFirst()).map { $1 - $0 }.max() ?? 0
        let passes = values.count >= 6 && values.count * 5 >= slots.count * 4
            && maxGap <= 2 * period + tolerance
        let quality = WindowQuality(slots: slots, validCount: values.count, maxGapSeconds: maxGap,
                                    maxAllowedGapSeconds: 2 * period, passes: passes)
        let feature: Feature?
        if passes {
            let value = median(values)
            switch input.role {
            case .front: feature = .frontRelativeElbowHeight(value)
            case .side: feature = .sideProjectedElbowDegrees(value)
            }
        } else {
            feature = nil
        }
        return .init(role: input.role, connectionEpoch: input.connectionEpoch, quality: quality,
                     feature: feature, wrongThrowCount: wrongThrow, wrongEpochCount: wrongEpoch,
                     unusableTimestampCount: unusableTimestamp)
    }

    private static func measure(_ observation: Observation, _ input: ViewInput,
                                _ arm: ThrowingArm) -> Result<Feature, Issue> {
        let points: [CaptureObservationTap.Point]
        switch observation.disposition {
        case let .pose(landmarks) where !landmarks.isEmpty: points = landmarks
        case .pose, .noBody: return .failure(.noBody)
        case .invalidLandmarks: return .failure(.invalidLandmarks)
        case .intentionalSkip, .busySkip: return .failure(.skipped)
        case .estimatorError: return .failure(.estimatorFailed)
        case .physicalDrop: return .failure(.notCaptured)
        case .indeterminate: return .failure(.indeterminate)
        }

        let basis = input.raster.imageBasis
        guard basis.supportsImagePlaneMetrics, observation.source.imageBasis == basis else {
            return .failure(.rasterMismatch)
        }
        var joints: [CaptureObservationTap.Point] = []
        for index in arm.indices {
            let matches = points.filter { $0.index == index }
            guard let point = matches.first else { return .failure(.missingJoint) }
            guard matches.count == 1, point.x.isFinite, point.y.isFinite else {
                return .failure(.invalidLandmarks)
            }
            // Match the existing arm visibility checks, including the edge margin.
            guard (0.03...0.97).contains(point.x), (0.03...0.97).contains(point.y) else {
                return .failure(.cropped)
            }
            guard let visibility = point.visibility, let presence = point.presence,
                  (0.5...1).contains(visibility), (0.5...1).contains(presence) else {
                return .failure(.lowConfidence)
            }
            joints.append(point)
        }
        let (shoulder, elbow, wrist) = (joints[0], joints[1], joints[2])
        switch input.role {
        case .front:
            guard (shoulder.x, shoulder.y) != (elbow.x, elbow.y),
                  (wrist.x, wrist.y) != (elbow.x, elbow.y) else { return .failure(.invalidLandmarks) }
            guard let length = input.preparationUpperArmPixels, length.isFinite, length > 0 else {
                return .failure(.missingPreparationLength)
            }
            let height = input.raster.upwardDifference(shoulder: shoulder, elbow: elbow) / length
            guard height.isFinite else { return .failure(.missingPreparationLength) }
            return .success(.frontRelativeElbowHeight(height))
        case .side:
            // Rotation and reflection in the pixel plane preserve the included angle.
            guard let angle = basis.imagePlaneAngleDegrees(first: shoulder, vertex: elbow, last: wrist) else {
                return .failure(.invalidLandmarks)
            }
            return .success(.sideProjectedElbowDegrees(angle))
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return sorted[middle - 1] / 2 + sorted[middle] / 2
        }
        return sorted[middle]
    }
}
