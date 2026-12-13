import Foundation

/// Converts authenticated source observations to the Count Up matcher's common clock.
enum LivePoseReleaseAdapter {
    typealias Pose = TwoViewPoseFeatures
    typealias Match = ThrowEventMatcher
    typealias Wire = LivePoseStream

    struct Clock {
        let connectionID: UUID
        /// Remote minus Mac, measured for this connection. Error must bound the whole stated span.
        let remoteMinusMacSeconds: Double
        let errorSeconds: Double
        let validSourceSeconds: ClosedRange<Double>

        var isValid: Bool {
            remoteMinusMacSeconds.isFinite && errorSeconds.isFinite && errorSeconds >= 0
                && validSourceSeconds.lowerBound.isFinite && validSourceSeconds.lowerBound >= 0
                && validSourceSeconds.upperBound.isFinite
                && macSeconds(validSourceSeconds.lowerBound) + errorSeconds >= 0
                && macSeconds(validSourceSeconds.lowerBound) + errorSeconds
                    <= macSeconds(validSourceSeconds.upperBound) - errorSeconds
                && macSeconds(validSourceSeconds.upperBound).isFinite
        }

        func macSeconds(_ sourceSeconds: Double) -> Double { sourceSeconds - remoteMinusMacSeconds }

        var certifiedCoverageUS: Match.Interval? {
            guard isValid,
                  let start = Int64(exactly: ((macSeconds(validSourceSeconds.lowerBound) + errorSeconds) * 1_000_000).rounded(.up)),
                  let end = Int64(exactly: ((macSeconds(validSourceSeconds.upperBound) - errorSeconds) * 1_000_000).rounded(.down)),
                  start <= end else { return nil }
            return start...end
        }

        func covers(mac lower: Double, through upper: Double) -> Bool {
            macSeconds(validSourceSeconds.lowerBound) + errorSeconds <= lower
                && upper <= macSeconds(validSourceSeconds.upperBound) - errorSeconds
        }
    }

    struct Timing {
        let frame: Wire.Frame
        let captureMacSeconds: Double
        let sentMacSeconds: Double
        let arrivedMacSeconds: Double
        let clockErrorSeconds: Double

        var captureToCallbackSeconds: Double { frame.callbackSeconds - frame.captureSeconds }
        var inferenceSeconds: Double? {
            guard let start = frame.inferenceStartedSeconds, let end = frame.inferenceFinishedSeconds else { return nil }
            return end - start
        }
        var captureToSendSeconds: Double { frame.sentSeconds - frame.captureSeconds }
        var estimatedSendToMacSeconds: Double { arrivedMacSeconds - sentMacSeconds }
        var estimatedCaptureToMacSeconds: Double { arrivedMacSeconds - captureMacSeconds }
    }

    enum WindowResult {
        case unavailable
        case insufficient(Pose.ViewResult)
        case uncertain(Pose.ViewResult)
        case ready(Window)
    }

    struct Window {
        let observation: Match.Observation
        let input: CountUpIntegration.PoseInput
        /// Keeps the explicit expected slots and nominal rejection reasons for local measurement.
        let nominal: Pose.ViewResult
        let range: Pose.RangeEvaluation
    }

    struct ViewBuffer {
        private struct StoredFrame {
            let timing: Timing
            var conflictMacSeconds: Double?
        }

        let scope: Match.Scope
        let setup: Wire.Setup
        let clock: Clock
        private let capacity: Int
        private var discardBefore: Double
        private var frames: [Int64: StoredFrame] = [:]

        init?(scope: Match.Scope, setup: Wire.Setup, clock: Clock, capacity: Int = 600) {
            guard setup.isValid, clock.isValid, setup.recordingID == scope.recordingID,
                  setup.connectionID == clock.connectionID, (1...1_200).contains(capacity) else { return nil }
            self.scope = scope
            self.setup = setup
            self.clock = clock
            self.capacity = capacity
            discardBefore = clock.macSeconds(setup.sourceOriginSeconds) + clock.errorSeconds
        }

        private var role: Pose.ViewRole { setup.view == .front ? .front : .side }
        fileprivate var matchView: Match.View { setup.view == .front ? .front : .side }

        var connection: Match.Connection {
            .init(id: setup.connectionID, calibratedFrom: tick(
                clock.macSeconds(clock.validSourceSeconds.lowerBound) + clock.errorSeconds, rounding: .up))
        }

        /// Call only after windows needing this interval have been evaluated and local evidence retained.
        mutating func discard(beforeMacSeconds time: Double) {
            guard time.isFinite, time > discardBefore else { return }
            discardBefore = time
            frames = frames.filter { $0.value.timing.captureMacSeconds >= time }
        }

        enum Intake {
            case accepted(Timing)
            case duplicate
            case conflictingSlot
            case invalid
            case full
        }

        @discardableResult
        mutating func ingest(_ frame: Wire.Frame, arrivalSeconds: Double) -> Intake {
            let converted = clock.macSeconds(frame.captureSeconds)
            guard frame.isValid(for: setup), clock.validSourceSeconds.contains(frame.captureSeconds),
                  clock.validSourceSeconds.contains(frame.sentSeconds),
                  arrivalSeconds.isFinite, arrivalSeconds >= 0, converted >= discardBefore - clock.errorSeconds else {
                return .invalid
            }
            let timing = Timing(frame: frame, captureMacSeconds: converted,
                                sentMacSeconds: clock.macSeconds(frame.sentSeconds), arrivedMacSeconds: arrivalSeconds,
                                clockErrorSeconds: clock.errorSeconds)
            if let prior = frames[frame.slot] {
                if prior.timing.frame == frame { return .duplicate }
                let conflict = max(prior.timing.arrivedMacSeconds, arrivalSeconds)
                let first = arrivalSeconds < prior.timing.arrivedMacSeconds ? timing : prior.timing
                frames[frame.slot] = .init(timing: first, conflictMacSeconds: min(conflict, prior.conflictMacSeconds ?? conflict))
                return .conflictingSlot
            }
            guard frames.count < capacity else { return .full }
            frames[frame.slot] = .init(timing: timing, conflictMacSeconds: nil)
            return .accepted(timing)
        }

        /// The release has already been bounded on the Mac clock. The source clock error
        /// here expands the pose window independently of the release uncertainty.
        func window(id: UUID, throwID: UUID, release: Match.Observation, arm: Pose.ThrowingArm,
                    rotation: Pose.RasterRotation, preparationUpperArmPixels: Double?, featureError: Double?,
                    receiptCutoffUS: Match.Tick, displayDeadlineUS: Match.Tick) throws -> WindowResult {
            guard release.scope == scope, case .release = release.kind, let releaseUS = release.capture else {
                return .unavailable
            }
            let cutoffUS = min(receiptCutoffUS, displayDeadlineUS)
            guard release.receivedAt <= cutoffUS, releaseUS.lowerBound >= 0 else { return .unavailable }
            let lowerRelease = Double(releaseUS.lowerBound) / 1_000_000
            let upperRelease = Double(releaseUS.upperBound) / 1_000_000
            let deadline = Double(cutoffUS) / 1_000_000
            let lower = lowerRelease - 0.30 - clock.errorSeconds
            let upper = upperRelease - 0.05 + clock.errorSeconds
            guard lower >= discardBefore, clock.covers(mac: lower, through: upper), upper <= deadline,
                  let coverageStart = tick(lower, rounding: .down), let coverageEnd = tick(upper, rounding: .up) else {
                return .unavailable
            }
            let schedule = Pose.Schedule(referenceSeconds: clock.macSeconds(setup.sourceOriginSeconds),
                                         periodSeconds: setup.period)
            let observations: [Pose.Observation] = frames.values.compactMap { slot in
                let time = slot.timing
                guard (lower..<upper).contains(time.captureMacSeconds) else { return nil }
                let frame = time.frame
                let disposition: Wire.Tap.Disposition
                if let conflict = slot.conflictMacSeconds, conflict <= deadline {
                    disposition = .indeterminate(.malformedCapture)
                } else {
                    disposition = frame.disposition
                }
                return .init(throwID: throwID, connectionEpoch: setup.connectionID, sequence: frame.slot,
                             source: .init(native: frame.native, sourceHostSeconds: frame.captureSeconds,
                                           imageBasis: setup.basis),
                             convertedCaptureSeconds: time.captureMacSeconds,
                             arrivalSeconds: time.arrivedMacSeconds, disposition: disposition)
            }
            let view = Pose.ViewInput(role: role, connectionEpoch: setup.connectionID, schedule: schedule,
                                      raster: .init(imageBasis: setup.basis, rotationToUpright: rotation),
                                      preparationUpperArmPixels: preparationUpperArmPixels, observations: observations)
            let releaseSeconds = lowerRelease...upperRelease
            let midpoint = lowerRelease + (upperRelease - lowerRelease) / 2
            let inspection = try Pose.evaluate(
                .init(startSeconds: midpoint - 0.30, endSeconds: midpoint - 0.05, displayDeadlineSeconds: deadline),
                throwID: throwID, arm: arm, front: role == .front ? view : nil, side: role == .side ? view : nil)
            guard let nominal = role == .front ? inspection.front : inspection.side else { return .unavailable }
            guard nominal.quality.passes else { return .insufficient(nominal) }
            guard let range = try Pose.evaluateRange(view, throwID: throwID, arm: arm, releaseSeconds: releaseSeconds,
                relativeClockErrorSeconds: clock.errorSeconds, deadline: deadline, featureError: featureError) else {
                return .uncertain(nominal)
            }
            let observation = Match.Observation(id: id, scope: scope, connectionID: setup.connectionID,
                kind: .poseWindow(matchView), capture: coverageStart...coverageEnd, receivedAt: cutoffUS)
            return .ready(.init(observation: observation, input: .init(view: view, featureError: featureError,
                relativeClockErrorSeconds: clock.errorSeconds), nominal: nominal, range: range))
        }
    }

    enum DartVisibility { case inHand, visiblySeparated, unclear }

    struct DirectFrame {
        let streamID: UUID
        let stamp: Wire.Tap.Stamp
        let visibility: DartVisibility
    }

    enum ReleaseEvidence {
        case visibleTransition(before: DirectFrame, after: DirectFrame)
        case movementProxy(stamp: Wire.Tap.Stamp)
    }

    struct ReleaseValidation {
        let streamID: UUID
        let absoluteTimingErrorSeconds: Double
    }

    enum ReleaseResult {
        case candidate(Match.Observation)
        case movementProxy
        case unverified
        case insufficientEvidence
        case late
    }

    /// A direct detector must be validated independently in the same capture configuration.
    /// A nil timing bound leaves even a visually labeled interval on hold.
    static func release(id: UUID, buffer: ViewBuffer, evidence: ReleaseEvidence,
                        validation: ReleaseValidation?, arrivalSeconds: Double,
                        receiptCutoffUS: Match.Tick) -> ReleaseResult {
        guard case let .visibleTransition(before, after) = evidence else { return .movementProxy }
        guard let validation, validation.streamID == buffer.setup.streamID else { return .unverified }
        let error = validation.absoluteTimingErrorSeconds
        guard error.isFinite, (0...2 * buffer.setup.period).contains(error) else { return .unverified }
        guard let receipt = tick(arrivalSeconds, rounding: .up), receipt <= receiptCutoffUS else { return .late }
        let clock = buffer.clock
        let setup = buffer.setup
        guard before.visibility == .inHand, after.visibility == .visiblySeparated,
              before.streamID == setup.streamID, after.streamID == setup.streamID,
              let first = before.stamp.sourceHostSeconds, let last = after.stamp.sourceHostSeconds,
              let firstPTS = before.stamp.native, let lastPTS = after.stamp.native,
              before.stamp.imageBasis == setup.basis, after.stamp.imageBasis == setup.basis,
              firstPTS.epoch == setup.nativeEpoch, lastPTS.epoch == setup.nativeEpoch,
              firstPTS.scale > 0, lastPTS.scale > 0,
              clock.validSourceSeconds.contains(first), clock.validSourceSeconds.contains(last),
              let firstSlot = setup.slot(at: first), let lastSlot = setup.slot(at: last),
              lastSlot > firstSlot, lastSlot - firstSlot == 1,
              (setup.period * 0.5...setup.period * 1.5).contains(last - first) else {
            return .insufficientEvidence
        }
        let nativeElapsed = Double(lastPTS.value) / Double(lastPTS.scale) - Double(firstPTS.value) / Double(firstPTS.scale)
        let uncertainty = clock.errorSeconds + error
        let lower = clock.macSeconds(first) - uncertainty
        let upper = clock.macSeconds(last) + uncertainty
        guard nativeElapsed > 0, abs(nativeElapsed - (last - first)) <= setup.period / 10,
              clock.covers(mac: lower, through: upper),
              let start = tick(lower, rounding: .down), let end = tick(upper, rounding: .up),
              end <= receipt else { return .insufficientEvidence }
        return .candidate(.init(id: id, scope: buffer.scope, connectionID: setup.connectionID,
            kind: .release(buffer.matchView), capture: start...end, receivedAt: receipt))
    }

    private static func tick(_ seconds: Double, rounding: FloatingPointRoundingRule) -> Match.Tick? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return Match.Tick(exactly: (seconds * 1_000_000).rounded(rounding))
    }
}
