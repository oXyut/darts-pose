import Foundation

extension LivePoseReleaseAdapter {
    /// Bind an independently measured timing bound to the deployed detector and stream.
    struct SideDetectorValidation {
        let streamID: UUID
        let detectorRevision: String
        let absoluteTimingErrorSeconds: Double
    }

    static func sideRelease(id: UUID, buffer: ViewBuffer, transition: SideReleaseDetector.Transition,
                            validation: SideDetectorValidation?, arrivalSeconds: Double,
                            receiptCutoffUS: Match.Tick) -> ReleaseResult {
        let setup = buffer.setup
        let first = transition.firstSeparated
        let confirmed = transition.confirmedAt
        guard setup.view == .side, transition.streamID == setup.streamID,
              transition.recordingID == setup.recordingID, transition.connectionID == setup.connectionID,
              first.imageBasis == setup.basis, confirmed.imageBasis == setup.basis,
              let firstTime = first.sourceHostSeconds, let confirmationTime = confirmed.sourceHostSeconds,
              let firstNative = first.native, let confirmationNative = confirmed.native,
              firstNative.epoch == setup.nativeEpoch, confirmationNative.epoch == setup.nativeEpoch,
              firstNative.scale > 0, confirmationNative.scale > 0,
              buffer.clock.validSourceSeconds.contains(firstTime),
              buffer.clock.validSourceSeconds.contains(confirmationTime),
              let firstSlot = setup.slot(at: firstTime), let confirmationSlot = setup.slot(at: confirmationTime),
              confirmationSlot > firstSlot, confirmationSlot - firstSlot == 1 else { return .insufficientEvidence }
        let elapsed = confirmationTime - firstTime
        let nativeElapsed = Double(confirmationNative.value) / Double(confirmationNative.scale)
            - Double(firstNative.value) / Double(firstNative.scale)
        guard arrivalSeconds.isFinite,
              buffer.clock.macSeconds(confirmationTime) + buffer.clock.errorSeconds <= arrivalSeconds,
              (setup.period * 0.5...setup.period * 1.5).contains(elapsed),
              nativeElapsed > 0, abs(elapsed - nativeElapsed) <= setup.period / 10 else {
            return .insufficientEvidence
        }
        let timingBound: ReleaseValidation?
        if let validation, validation.detectorRevision == SideReleaseDetector.revision {
            timingBound = .init(streamID: validation.streamID,
                                absoluteTimingErrorSeconds: validation.absoluteTimingErrorSeconds)
        } else {
            timingBound = nil
        }

        return release(id: id, buffer: buffer,
            evidence: .visibleTransition(
                before: .init(streamID: transition.streamID, stamp: transition.lastHeld, visibility: .inHand),
                after: .init(streamID: transition.streamID, stamp: first, visibility: .visiblySeparated)),
            validation: timingBound, arrivalSeconds: arrivalSeconds, receiptCutoffUS: receiptCutoffUS)
    }
}

/// A timing bound verified independently on the same side-camera installation.
/// It is bound to the authenticated stream only after that stream announces its raster.
struct SideReleaseTiming {
    let detectorRevision: String
    let captureCompatibilityID: String
    let independentReferenceID: String
    let basis: CaptureObservationTap.ImageBasis
    let maximumTimingErrorSeconds: Double

    func isVerified(for compatibility: String) -> Bool {
        detectorRevision == SideReleaseDetector.revision && captureCompatibilityID == compatibility
            && !independentReferenceID.isEmpty && basis.supportsImagePlaneMetrics && basis.mirrored == false
            && basis.estimatorRevision == LivePoseStream.estimatorRevision
            && (0...(2.0 / Double(LivePoseStream.framesPerSecond))).contains(maximumTimingErrorSeconds)
    }

    func bind(to setup: LivePoseStream.Setup, compatibility: String) -> LivePoseReleaseAdapter.SideDetectorValidation? {
        guard isVerified(for: compatibility), setup.view == .side, setup.basis == basis else { return nil }
        return .init(streamID: setup.streamID, detectorRevision: detectorRevision,
                     absoluteTimingErrorSeconds: maximumTimingErrorSeconds)
    }
}

struct SideReleaseSeries {
    struct Entry: Codable {
        let schemaVersion: Int
        let id: UUID
        let transition: SideReleaseDetector.Transition
        let arrivedAt: Double
    }

    private var entries: [Entry] = []
    private struct Identity: Hashable {
        let stream: UUID
        let slot: Int64
    }

    private var seen: Set<Identity> = []

    mutating func record(_ transition: SideReleaseDetector.Transition, arrivedAt: Double,
                         setup: LivePoseStream.Setup) -> Entry? {
        guard setup.view == .side, transition.streamID == setup.streamID,
              transition.recordingID == setup.recordingID, transition.connectionID == setup.connectionID,
              arrivedAt.isFinite, arrivedAt >= 0,
              let captured = transition.lastHeld.sourceHostSeconds, let slot = setup.slot(at: captured),
              seen.insert(.init(stream: setup.streamID, slot: slot)).inserted else { return nil }
        let entry = Entry(schemaVersion: 1, id: UUID(), transition: transition, arrivedAt: arrivedAt)
        entries.removeAll { $0.arrivedAt < arrivedAt - 6 }
        entries.append(entry)
        return entry
    }

    func candidates(buffer: LivePoseReleaseAdapter.ViewBuffer, timing: SideReleaseTiming?,
                    captureCompatibilityID: String, cutoffUS: ThrowEventMatcher.Tick) -> [ThrowEventMatcher.Observation] {
        guard let validation = timing?.bind(to: buffer.setup, compatibility: captureCompatibilityID) else { return [] }
        return entries.compactMap { entry in
            if case .candidate(let observation) = LivePoseReleaseAdapter.sideRelease(id: entry.id, buffer: buffer,
                transition: entry.transition, validation: validation, arrivalSeconds: entry.arrivedAt,
                receiptCutoffUS: cutoffUS) { return observation }
            return nil
        }
    }
}
