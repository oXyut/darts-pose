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
        var requiresSideDetector = true
    }

    let request: Request
    private let send: (Wire.Packet) -> Void
    private let sidePreparation: SideReleaseDetector.Preparation?
    private let sendRelease: (SideReleaseDetector.Transition) -> Void
    private let sideUnavailable: () -> Void
    private var sideDetector: SideReleaseDetector?
    private(set) var sideRaster: (setup: Wire.Setup, area: SideReleaseDetector.Area)?
    private let pendingDelivery = DispatchSemaphore(value: 4)
    private var capture: Wire.Capture?
    private var lastPreviewSeconds = -Double.infinity

    init(request: Request, sidePreparation: SideReleaseDetector.Preparation?,
         send: @escaping (Wire.Packet) -> Void,
         sendRelease: @escaping (SideReleaseDetector.Transition) -> Void,
         sideUnavailable: @escaping () -> Void) {
        self.request = request
        self.sidePreparation = sidePreparation
        self.send = send
        self.sendRelease = sendRelease
        self.sideUnavailable = sideUnavailable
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
            if setup.view == .side {
                if let sidePreparation, let detector = sidePreparation.detector(for: setup) {
                    sideDetector = detector
                    sideRaster = (setup, sidePreparation.background.area)
                } else if request.requiresSideDetector {
                    DispatchQueue.main.async { [sideUnavailable] in sideUnavailable() }
                }
            }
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

    /// Runs on the capture queue after inference on the same original buffer.
    func observeSide(stamp: CaptureObservationTap.Stamp, pixels: SideReleaseDetector.Pixels?,
                     landmarks: [SideReleaseDetector.Landmark]) {
        guard let pixels, let stream = sideRaster?.setup.streamID,
              case .direct(let transition)? = sideDetector?.ingest(.init(streamID: stream, stamp: stamp,
                                                                         pixels: pixels, landmarks: landmarks)),
              pendingDelivery.wait(timeout: .now()) == .success else { return }
        DispatchQueue.main.async { [pendingDelivery, sendRelease] in
            defer { pendingDelivery.signal() }
            sendRelease(transition)
        }
    }

    func shouldRenderPreview(captureSeconds: Double) -> Bool {
        guard captureSeconds - lastPreviewSeconds >= 0.124 else { return false }
        lastPreviewSeconds = captureSeconds
        return true
    }
}
