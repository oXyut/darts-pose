import Foundation

@main
enum LivePoseReleaseAdapterSmoke {
    typealias Adapter = LivePoseReleaseAdapter
    typealias Wire = LivePoseStream
    typealias Match = ThrowEventMatcher
    typealias Tap = CaptureObservationTap

    static let recording = UUID()
    static let scope = Match.Scope(gameID: UUID(), recordingID: recording)
    static let throwID = UUID()
    static let cutoff: Int64 = 6_400_000
    static let display: Int64 = 8_100_000
    static let landmarks: [Tap.Point] = [
        .init(index: 12, x: 0.35, y: 0.60, z: 0, visibility: 0.93, presence: 0.95),
        .init(index: 14, x: 0.50, y: 0.48, z: 0, visibility: 0.93, presence: 0.95),
        .init(index: 16, x: 0.57, y: 0.55, z: 0, visibility: 0.93, presence: 0.95)
    ]

    static func main() throws {
        let frontSetup = setup(.front, offset: 2)
        let sideSetup = setup(.side, offset: -0.5)
        let frontClock = clock(frontSetup, offset: 2)
        let sideClock = clock(sideSetup, offset: -0.5)
        let front = stream(frontSetup, clock: frontClock)
        let side = stream(sideSetup, clock: sideClock)
        let release = try directRelease(side)
        guard case .ready(let frontResult) = try window(front, release: release),
              case .ready(let sideResult) = try window(side, release: release) else {
            preconditionFailure("Both 30 Hz inputs must pass across the release and clock uncertainty")
        }
        precondition(frontResult.range.validSamples >= 6 && sideResult.range.validSamples >= 6)
        precondition(frontResult.range.verifiedBounds != nil && sideResult.range.verifiedBounds != nil)
        precondition(frontResult.nominal.quality.validFraction == 1 && sideResult.nominal.quality.validFraction == 1)
        try integration(front: front, side: side, release: release, results: [frontResult, sideResult])
        try qualityFailures(frontSetup, clock: frontClock)
        try evidenceFailures(side)
        print("Synthetic analysis: both 30 Hz views, interval matching, missing/late slots, and release hold cases passed")
    }

    static func setup(_ view: Wire.View, offset: Double, fps: Int = 30,
                      revision: String = Wire.estimatorRevision, recordingID: UUID = recording) -> Wire.Setup {
        .init(streamID: UUID(), recordingID: recordingID, connectionID: UUID(), view: view,
              sourceOriginSeconds: 1.005 + offset, sourceFramesPerSecond: fps, nativeEpoch: 2,
              basis: .init(version: 1, width: 1920, height: 1080, inputOrientation: "up", mirrored: false,
                           space: "mediapipe-normalized-input-xy", estimatorRevision: revision))
    }

    static func clock(_ setup: Wire.Setup, offset: Double, error: Double = 0.001) -> Adapter.Clock {
        .init(connectionID: setup.connectionID, remoteMinusMacSeconds: offset, errorSeconds: error,
              validSourceSeconds: max(0, offset)...(20 + offset))
    }

    static func stamp(_ setup: Wire.Setup, slot: Int) -> Tap.Stamp {
        .init(native: .init(value: Int64(slot), scale: Int32(setup.sourceFramesPerSecond), epoch: setup.nativeEpoch),
              sourceHostSeconds: setup.sourceOriginSeconds.addingProduct(Double(slot), setup.period),
              imageBasis: setup.basis)
    }

    static func stream(_ setup: Wire.Setup, clock: Adapter.Clock, lost: Set<Int> = [],
                       late: Set<Int> = [], dispositions: [Int: Tap.Disposition] = [:]) -> Adapter.ViewBuffer {
        guard var producer = Wire.Capture(setup: setup),
              var receiver = Adapter.ViewBuffer(scope: scope, setup: setup, clock: clock) else {
            preconditionFailure("Invalid synthetic wire setup")
        }
        precondition(Wire.encode(.setup(setup)).flatMap(Wire.decode) == .setup(setup))
        var packets: [(Wire.Frame, Double)] = []
        let first = Int(4.5 * Double(setup.sourceFramesPerSecond))
        let end = Int(5.1 * Double(setup.sourceFramesPerSecond))
        for index in first..<end where !lost.contains(index) {
            let stamp = stamp(setup, slot: index)
            let observed = stamp.sourceHostSeconds!
            let callback = observed + 0.003
            let ticket = producer.reserve(stamp: stamp, callbackSeconds: callback)!
            precondition(producer.reserve(stamp: stamp, callbackSeconds: callback) == nil)
            let result = dispositions[index] ?? .pose(landmarks)
            let inference: ClosedRange<Double>?
            switch result {
            case .pose, .noBody, .invalidLandmarks, .estimatorError:
                inference = (observed + 0.004)...(observed + 0.015)
            default: inference = nil
            }
            let frame = ticket.finish(result, inference: inference).sending(at: observed + 0.020)
            guard let encoded = Wire.encode(.frame(frame)), encoded.count <= Wire.packetLimit,
                  case .frame(let decoded)? = Wire.decode(encoded), decoded == frame else {
                preconditionFailure("The synthetic analysis frame must survive wire encoding")
            }
            let arrival = late.contains(index) ? 9 : 6.26 - Double(index) / 1_000
            packets.append((frame, arrival))
        }
        for (frame, arrival) in packets.reversed() {
            guard case .accepted(let timing) = receiver.ingest(frame, arrivalSeconds: arrival) else {
                preconditionFailure("Observed timestamps must survive reverse delivery")
            }
            precondition(timing.captureMacSeconds == clock.macSeconds(frame.captureSeconds))
            precondition(abs(timing.captureToCallbackSeconds - 0.003) < 1e-10)
            precondition(timing.clockErrorSeconds == clock.errorSeconds)
            precondition(timing.estimatedCaptureToMacSeconds == arrival - timing.captureMacSeconds)
            precondition(abs(timing.captureToSendSeconds - 0.020) < 1e-10)
            precondition(abs(timing.estimatedSendToMacSeconds - (arrival - timing.sentMacSeconds)) < 1e-10)
            if let duration = timing.inferenceSeconds { precondition(abs(duration - 0.011) < 1e-10) }
            guard case .duplicate = receiver.ingest(frame, arrivalSeconds: arrival + 0.1) else {
                preconditionFailure("Duplicate datagram must not contribute a second sample")
            }
        }
        return receiver
    }

    static func window(_ buffer: Adapter.ViewBuffer, release: Match.Observation, featureError: Double? = 0.01)
        throws -> Adapter.WindowResult {
        try buffer.window(id: UUID(), throwID: throwID, release: release, arm: .right, rotation: .up,
                          preparationUpperArmPixels: 300, featureError: featureError,
                          receiptCutoffUS: cutoff, displayDeadlineUS: display)
    }

    static func fixedRelease(_ setup: Wire.Setup) -> Match.Observation {
        .init(id: UUID(), scope: scope, connectionID: setup.connectionID, kind: .release(.side),
              capture: 6_000_000...6_000_000, receivedAt: 6_100_000)
    }

    static func evidence(_ buffer: Adapter.ViewBuffer, afterSlot: Int = 150) -> Adapter.ReleaseEvidence {
        .visibleTransition(
            before: .init(streamID: buffer.setup.streamID, stamp: stamp(buffer.setup, slot: 149), visibility: .inHand),
            after: .init(streamID: buffer.setup.streamID, stamp: stamp(buffer.setup, slot: afterSlot),
                         visibility: .visiblySeparated))
    }

    static func directRelease(_ buffer: Adapter.ViewBuffer) throws -> Match.Observation {
        let validation = Adapter.ReleaseValidation(streamID: buffer.setup.streamID, absoluteTimingErrorSeconds: 0.001)
        guard case .candidate(let release) = Adapter.release(id: UUID(), buffer: buffer, evidence: evidence(buffer),
                validation: validation, arrivalSeconds: 6.24, receiptCutoffUS: cutoff) else {
            preconditionFailure("Adjacent synthetic direct observations must produce a bounded candidate")
        }
        precondition(release.capture?.contains(6_000_000) == true && release.receivedAt == 6_240_000)
        return release
    }

    static func qualityFailures(_ setup: Wire.Setup, clock: Adapter.Clock) throws {
        let lowSetup = self.setup(.front, offset: 2, fps: 15)
        let low = stream(lowSetup, clock: self.clock(lowSetup, offset: 2))
        guard case .insufficient(let slow) = try window(low, release: fixedRelease(setup)),
              slow.quality.validCount == slow.quality.expectedCount, slow.quality.validCount < 6 else {
            preconditionFailure("15 Hz must fail even with full delivery")
        }
        let missing = stream(setup, clock: clock, lost: [141], late: [145])
        guard case .insufficient(let sparse) = try window(missing, release: fixedRelease(setup)) else {
            preconditionFailure("Six out of eight expected slots must fail")
        }
        precondition(sparse.quality.expectedCount == 8 && sparse.quality.validCount == 6)
        precondition(sparse.quality.slots.contains { if case .failure(.missing) = $0.result { return true }; return false })
        precondition(sparse.quality.slots.contains { if case .failure(.late) = $0.result { return true }; return false })
        let clustered = stream(setup, clock: clock, lost: [141, 142])
        guard case .insufficient(let gap) = try window(clustered, release: fixedRelease(setup)) else {
            preconditionFailure("A gap of three periods must fail")
        }
        precondition(gap.quality.maxGapSeconds > gap.quality.maxAllowedGapSeconds)
        var unreliable = stream(setup, clock: clock, dispositions: [141: .physicalDrop, 142: .estimatorError, 143: .busySkip])
        guard case .insufficient(let failed) = try window(unreliable, release: fixedRelease(setup)) else {
            preconditionFailure("Failure dispositions cannot count as valid")
        }
        let issues = failed.quality.slots.compactMap { slot -> Adapter.Pose.Issue? in
            if case .failure(let reason) = slot.result { return reason }
            return nil
        }
        precondition(issues == [.notCaptured, .estimatorFailed, .skipped])
        unreliable.discard(beforeMacSeconds: 5.9)
        guard case .unavailable = try window(unreliable, release: fixedRelease(setup)) else {
            preconditionFailure("A truncated history must not qualify")
        }
        let replaced = self.setup(.front, offset: 2)
        var fresh = Adapter.ViewBuffer(scope: scope, setup: replaced, clock: self.clock(replaced, offset: 2))!
        var old = Wire.Capture(setup: setup)!
        let stale = old.reserve(stamp: stamp(setup, slot: 142), callbackSeconds: 8)!
            .finish(.busySkip).sending(at: 8)
        guard case .invalid = fresh.ingest(stale, arrivalSeconds: 6.2) else {
            preconditionFailure("Old connection traffic must be rejected")
        }
        precondition(Adapter.ViewBuffer(scope: scope, setup: replaced, clock: clock) == nil)
        let wrongModel = self.setup(.front, offset: 2, revision: "other")
        precondition(Wire.Capture(setup: wrongModel) == nil)
        let wrongRun = self.setup(.front, offset: 2, recordingID: UUID())
        precondition(Adapter.ViewBuffer(scope: scope, setup: wrongRun, clock: self.clock(wrongRun, offset: 2)) == nil)
        let wideClock = self.clock(setup, offset: 2, error: 0.14)
        let unsure = stream(setup, clock: wideClock)
        guard case .uncertain = try window(unsure, release: fixedRelease(setup)) else {
            preconditionFailure("Nominal quality alone cannot cover an excessive clock bound")
        }
        let noGeometry = stream(setup, clock: clock)
        guard case .ready(let result) = try window(noGeometry, release: fixedRelease(setup), featureError: nil) else {
            preconditionFailure("Feature may remain available as an unverified measurement")
        }
        precondition(result.range.verifiedBounds == nil)
    }

    static func evidenceFailures(_ buffer: Adapter.ViewBuffer) throws {
        let validation = Adapter.ReleaseValidation(streamID: buffer.setup.streamID, absoluteTimingErrorSeconds: 0.001)
        guard case .unverified = Adapter.release(id: UUID(), buffer: buffer, evidence: evidence(buffer),
                validation: nil, arrivalSeconds: 6.24, receiptCutoffUS: cutoff),
              case .movementProxy = Adapter.release(id: UUID(), buffer: buffer,
                evidence: .movementProxy(stamp: stamp(buffer.setup, slot: 150)), validation: validation,
                arrivalSeconds: 6.24, receiptCutoffUS: cutoff),
              case .insufficientEvidence = Adapter.release(id: UUID(), buffer: buffer, evidence: evidence(buffer, afterSlot: 151),
                validation: validation, arrivalSeconds: 6.24, receiptCutoffUS: cutoff),
              case .late = Adapter.release(id: UUID(), buffer: buffer, evidence: evidence(buffer),
                validation: validation, arrivalSeconds: 6.401, receiptCutoffUS: cutoff) else {
            preconditionFailure("A proxy, unverified detector, missing adjacent frame or late evidence must stay out of matching")
        }
    }

    static func integration(front: Adapter.ViewBuffer, side: Adapter.ViewBuffer,
                            release: Match.Observation, results: [Adapter.Window]) throws {
        let boardConnection = UUID()
        let impact = Match.Observation(id: UUID(), scope: scope, connectionID: boardConnection, kind: .impact,
                                       capture: 6_150_000...6_153_000, receivedAt: 6_220_000)
        let position = CountUpCore.Position(round: 1, throwInRound: 1)
        let slot = Match.Slot(id: throwID, disposition: .retained, impactSearch: 6_100_000...6_200_000,
                              displayDeadline: display)
        var game = try CountUpIntegration(gameID: scope.gameID, recordingID: scope.recordingID,
            configuration: .init(conditions: .init(playerID: "synthetic", aimID: "bull", throwingArm: .right,
                equipmentID: "fixture", captureCompatibilityID: "two-view-30"),
                algorithmRevision: "synthetic", frontBoundary: 0, sideAngleDegrees: 1...179),
            flightTimeUS: 100_000...220_000, readiness: .init(calibratedBoard: true, frontAndSidePoseReady: true,
                synchronizedSources: true, independentlyReadableThrowScores: true, storageReady: true))
        _ = game.acceptDisplay(.started, eventID: "start", observedAtUS: 4_000_000)
        _ = game.acceptDisplay(.individual(position: position, points: 20), eventID: "score", observedAtUS: 6_230_000)
        let result = try game.measure(.init(scope: scope,
            connections: [.board: .init(id: boardConnection, calibratedFrom: 0), .front: front.connection, .side: side.connection],
            slots: [.init(position: position, candidate: slot)], observations: [impact, release] + results.map(\.observation),
            board: [:], pose: Dictionary(uniqueKeysWithValues: results.map { ($0.observation.id, $0.input) }),
            receiptCutoff: cutoff, decisionTime: cutoff))
        precondition(result.rejections.isEmpty && result.throwsInOrder.first?.hasBothViews == true)
        precondition(game.measurements[position]?.front?.verifiedBounds != nil)
        precondition(game.measurements[position]?.side?.verifiedBounds != nil)
    }
}
