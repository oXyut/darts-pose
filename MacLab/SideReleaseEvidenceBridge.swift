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
        guard (setup.period * 0.5...setup.period * 1.5).contains(elapsed),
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
