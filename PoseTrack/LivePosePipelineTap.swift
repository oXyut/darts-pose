import Foundation

/// Reserves slots on Pipeline's capture queue. Completed frames may be offered
/// from the inference queue. The delivery callback runs on the main queue.
final class LivePosePipelineTap {
    typealias Wire = LivePoseStream

    struct Request {
        let streamID: UUID
        let recordingID: UUID
        let connectionID: UUID
        let view: Wire.View
        let startSourceSeconds: Double
    }

    let request: Request
    private let send: (Wire.Packet) -> Void
    private let pendingDelivery = DispatchSemaphore(value: 4)
    private var capture: Wire.Capture?
    private var lastPreviewSeconds = -Double.infinity

    init(request: Request, send: @escaping (Wire.Packet) -> Void) {
        self.request = request
        self.send = send
    }

    func reserve(_ stamp: CaptureObservationTap.Stamp, callbackSeconds: Double,
                 dropped: Bool = false) -> Wire.PendingFrame? {
        guard let sourceTime = stamp.sourceHostSeconds, sourceTime >= request.startSourceSeconds else { return nil }
        if capture == nil {
            guard let native = stamp.native, let basis = stamp.imageBasis else { return nil }
            let setup = Wire.Setup(streamID: request.streamID, recordingID: request.recordingID,
                                  connectionID: request.connectionID, view: request.view,
                                  sourceOriginSeconds: request.startSourceSeconds,
                                  sourceFramesPerSecond: Wire.framesPerSecond, nativeEpoch: native.epoch, basis: basis)
            guard let configured = Wire.Capture(setup: setup) else { return nil }
            capture = configured
            DispatchQueue.main.async { [send] in send(.setup(setup)) }
        }
        return capture?.reserve(stamp: stamp, callbackSeconds: callbackSeconds, dropped: dropped)
    }

    /// Limit queued work during main-queue stalls. Absent packets remain missing expected slots.
    func offer(_ frame: Wire.CompletedFrame) {
        guard pendingDelivery.wait(timeout: .now()) == .success else { return }
        DispatchQueue.main.async { [pendingDelivery, send] in
            defer { pendingDelivery.signal() }
            send(.frame(frame.sending(at: LabClock.now)))
        }
    }

    func shouldRenderPreview(captureSeconds: Double) -> Bool {
        guard captureSeconds - lastPreviewSeconds >= 0.124 else { return false }
        lastPreviewSeconds = captureSeconds
        return true
    }
}
