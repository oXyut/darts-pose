import UIKit
import AVFoundation
import Combine
import CoreImage
import CryptoKit
import Foundation
import MediaPipeTasksVision

struct Joint: Codable {
    let i: Int
    let x, y, z: Float
    let visibility, presence: Float?
}
struct PoseFrame: Codable {
    let t_ms: Int
    let inference_ms: Double
    let joints: [Joint]
}
struct RunInfo: Codable {
    let schema_version = 1
    let model = "pose_landmarker_lite"
    let camera_position: String
    var coordinate_space = "normalized_unmirrored_portrait"
    var capture_orientation: String?
    let start_utc: Date
    let target_pose_fps, requested_capture_fps, width, height: Int
    var pose_busy_skips = 0
    var camera_frames = 0
    var camera_dropped = 0
    var video_frames = 0
    var video_dropped = 0
    var pose_attempts = 0
    var pose_errors = 0
    var pose_rows = 0
    var pose_detected = 0
    var last_video_ms = 0
    var capture_timing: CaptureTiming?
}
struct Telemetry {
    var camera = 0.0
    var pose = 0.0
    var drops = 0
    var latency = 0.0
}
enum TrackError: LocalizedError {
    case noCamera, cameraDenied, noModel, badCapture, unsupportedFPS(Int), unexpectedOrientation, noFrames, writer(String), interrupted
    var errorDescription: String? {
        switch self {
        case .noCamera: return "選択したカメラが見つかりません。iPhone実機で実行してください。"
        case .cameraDenied: return "設定でPoseTrackのカメラアクセスを許可してください。"
        case .noModel: return "モデルがありません。Macで tools/fetch-model.sh を実行して再ビルドしてください。"
        case .unsupportedFPS(let fps): return "選択したカメラには \(fps) FPS の対応フォーマットがありません。別のFPSを選んでください。"
        case .unexpectedOrientation: return "選択した画面の向きで映像を取得できませんでした。向きを決めてからカメラを再開してください。"
        case .badCapture: return "カメラを構成できませんでした。"
        case .noFrames: return "録画フレームがありません。少し待ってから停止してください。"
        case .writer(let reason): return "保存に失敗: \(reason)"
        case .interrupted: return "カメラが中断されました。"
        }
    }
}

enum CaptureLayout: String, Equatable {
    case portrait, landscapeLeft = "landscape_left", landscapeRight = "landscape_right"
    case upsideDown = "portrait_upside_down"

    var landscape: Bool { self == .landscapeLeft || self == .landscapeRight }
    var coordinateSpace: String {
        switch self {
        case .portrait: return "normalized_unmirrored_portrait"
        case .upsideDown: return "normalized_unmirrored_portrait_upside_down"
        case .landscapeLeft, .landscapeRight: return "normalized_unmirrored_landscape"
        }
    }
    func matches(width: Int, height: Int) -> Bool {
        width>0 && height>0 && (landscape ? width>height : height>width)
    }
    var angle: Int {
        switch self {
        case .portrait: return 90
        case .upsideDown: return 270
        case .landscapeLeft: return 180
        case .landscapeRight: return 0
        }
    }
}

struct AlignedPreview {
    let image: CGImage
    let joints: [Joint]
    let captureHostS: Double?
}

final class Pipeline: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let isIPad = UIDevice.current.userInterfaceIdiom == .pad
    @Published private(set) var ready = false
    @Published private(set) var multitaskingCamera: Bool?
    @Published private(set) var captureLayout: CaptureLayout = .portrait
    private var requestedLayout: CaptureLayout = .portrait
    private var activeLayout: CaptureLayout = .portrait
    @Published private(set) var recording = false
    @Published private(set) var saving = false
    @Published private(set) var preview: AlignedPreview?
    var joints: [Joint] { preview?.joints ?? [] }
    @Published private(set) var stats = Telemetry()
    @Published private(set) var runs: [URL] = []
    @Published var error: String?
    @Published private(set) var targetFPS = 20
    @Published private(set) var captureFPS = 30
    @Published private(set) var frontCamera = false
    @Published private(set) var switchingCamera = false

    // The capture callbacks and all capture/recording mutations use this queue.
    private let capture = DispatchQueue(label: "pose.capture", qos: .userInitiated)
    private let inference = DispatchQueue(label: "pose.inference", qos: .userInitiated)
    private lazy var previewRenderer = CIContext(options: [.cacheIntermediates: false])
    private var inFlight = false
    private var generation = 0
    private var requestedCaptureFPS = 30
    private var position: AVCaptureDevice.Position = .back
    private var latestLatency = 0.0
    private var reassertedLayout = false
    private let output = AVCaptureVideoDataOutput()
    private var model: PoseLandmarker?
    private var livePoseTap: LivePosePipelineTap?
    private var sideReleasePreparation: SideReleaseDetector.Preparation?

    /// Called by the local side-camera calibration workflow while the writer is idle.
    func setSideReleasePreparation(_ preparation: SideReleaseDetector.Preparation?) {
        capture.async {
            guard !LabBuildScope.diagnostics else { return }
            if preparation != nil {
                guard self.labID == nil, self.take == nil, !self.writing else { return }
            }
            self.sideReleasePreparation = preparation
        }
    }

    /// Opt in before the Count Up run is armed. The caller owns authorization and transport.
    func setLivePoseAnalysis(_ request: LivePosePipelineTap.Request?,
                             send: @escaping (LivePoseStream.Packet) -> Void,
                             sendRelease: @escaping (SideReleaseDetector.Transition) -> Void = { _ in },
                             sideUnavailable: @escaping () -> Void = {},
                             completed: @escaping (Bool) -> Void) {
        capture.async {
            if let request {
                guard !LabBuildScope.diagnostics, self.active, self.labID == nil, self.take == nil,
                      !self.writing,
                      self.requestedCaptureFPS == LivePoseStream.framesPerSecond,
                      request.view != .side || !request.requiresSideDetector || self.sideReleasePreparation != nil,
                      request.startSourceSeconds.isFinite, request.startSourceSeconds > LabClock.now,
                      let asset = Bundle.main.url(forResource: "pose_landmarker_lite", withExtension: "task"),
                      let modelBytes = try? Data(contentsOf: asset, options: .mappedIfSafe) else {
                    DispatchQueue.main.async { completed(false) }
                    return
                }
                let revision = "blazepose-lite-video-cpu/sha256:"
                    + SHA256.hash(data: modelBytes).map { String(format: "%02x", $0) }.joined()
                guard revision == LivePoseStream.estimatorRevision, request.startSourceSeconds > LabClock.now else {
                    DispatchQueue.main.async { completed(false) }
                    return
                }
                self.livePoseTap = LivePosePipelineTap(request: request,
                    sidePreparation: request.view == .side ? self.sideReleasePreparation : nil,
                    send: send, sendRelease: sendRelease, sideUnavailable: sideUnavailable)
            } else {
                self.livePoseTap = nil
            }
            DispatchQueue.main.async { completed(true) }
        }
    }

    private var recordingLivePoseTap: LivePosePipelineTap? {
        guard let livePoseTap, take != nil, labID == livePoseTap.request.recordingID,
              captureObservationTap == nil else { return nil }
        return livePoseTap
    }
    private var observationEstimatorRevision: String?
    private var take: Take?
    private struct ObservationRequest {
        let tap: CaptureObservationTap
        let pump: CaptureTraceSessionPump
    }
    @Published private(set) var diagnosticsArmed = false
    private var nextObservation: CaptureTraceSessionPump?
    private var activeObservation: ObservationRequest?
    private var captureObservationTap: CaptureObservationTap? { activeObservation?.tap }

    // Arms only the next actual take. The sink must not write on the capture queue.
    func setCaptureObservationPump(_ pump: CaptureTraceSessionPump?, completed: @escaping (Bool) -> Void) {
        capture.async {
            let allowed = self.take == nil && self.labID == nil && !self.writing
            if allowed {
                if pump != nil { self.loadObservationEstimatorRevision() }
                self.nextObservation = pump
            }
            DispatchQueue.main.async {
                if allowed { self.diagnosticsArmed = pump != nil }
                completed(allowed)
            }
        }
    }

    private func loadObservationEstimatorRevision() {
        guard observationEstimatorRevision == nil,
              let asset = Bundle.main.url(forResource: "pose_landmarker_lite", withExtension: "task"),
              let bytes = try? Data(contentsOf: asset, options: .mappedIfSafe) else { return }
        observationEstimatorRevision = "blazepose-lite-video-cpu/sha256:"
            + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func beginObservation(session: UUID? = nil, prepared: (CaptureTraceOwner.ReservationScope, CaptureTraceSessionPump)? = nil) {
        let pump: CaptureTraceSessionPump
        let reservation = prepared?.0
        if let prepared { pump = prepared.1 }
        else {
            guard let armed = nextObservation else { return }
            pump = armed
        }
        // A diagnostic request owns its pump and cannot borrow a manual opt-in.
        if prepared == nil || nextObservation === pump {
            nextObservation = nil
            DispatchQueue.main.async { self.diagnosticsArmed = false }
        }
        let tap = CaptureObservationTap(diagnosticWindow: take?.diagnosticWindow) {
            pump.submit($0, reservation: reservation)
        }
        activeObservation = ObservationRequest(tap: tap, pump: pump)
        tap.begin(take: reservation?.take ?? UUID(), session: session, orientation: activeLayout.rawValue)
    }
    private var camera: AVCaptureDevice?
    private var active = false
    private var writing = false
    private var epoch: CMTime?
    private var lastPoseMS = -1_000_000
    private var nextPoseMS: Double?
    private var limit = 20
    private var count = 0
    private var callbacks = 0
    private var lost = 0
    private var statsStart = ProcessInfo.processInfo.systemUptime
    private let root = LabBuildScope.documentsDirectory.appendingPathComponent("PoseTrack", isDirectory: true)
    private var evidenceRoot: URL {
        LabBuildScope.applicationSupportDirectory.appendingPathComponent("CountUpEvidence", isDirectory: true)
    }

    func checkEvidenceWriter(_ completion: @escaping (Bool) -> Void) {
        capture.async {
            let usable = self.active && self.lastCameraDimensions != nil && self.labID == nil && self.take == nil
                && !self.writing && (try? self.prepareEvidenceRoot()) != nil
            DispatchQueue.main.async { completion(usable) }
        }
    }

    private func prepareEvidenceRoot() throws -> URL {
        var destination = evidenceRoot
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let directoryAttrs = try fm.attributesOfItem(atPath: destination.path)
        guard values.isDirectory == true, values.isSymbolicLink != true,
              let mode = directoryAttrs[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0,
              let space = try fm.attributesOfFileSystem(forPath: destination.path)[.systemFreeSize] as? NSNumber,
              space.int64Value >= EvidenceRecordingPolicy.sourcePreflightBytes else { throw CocoaError(.fileWriteNoPermission) }
        var privateValues = URLResourceValues()
        privateValues.isExcludedFromBackup = true
        try destination.setResourceValues(privateValues)
        return destination
    }


    override init() {
        super.init()
        refresh()
        capture.async { [weak self] in
            guard let self else { return }
            do { try LocalRecordingStore.recover(under: self.root) }
            catch { self.report(error) }
            DispatchQueue.main.async { self.refresh() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(cameraInterrupted),
            name: AVCaptureSession.wasInterruptedNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(cameraInterrupted),
            name: AVCaptureSession.runtimeErrorNotification, object: session)
    }

    @objc private func cameraInterrupted(_ notification: Notification) {
        report(TrackError.interrupted); suspend(observationReason: .interrupted)
    }

    func refresh() {
        let all = (try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        runs = all.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("run.json").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func discardRun(_ run: URL) {
        capture.async {
            guard self.take == nil, self.labPrepared == nil, !self.writing else { return }
            do {
                try LocalRecordingStore.discard(run, under: self.root)
                DispatchQueue.main.async { self.refresh() }
            } catch { self.report(error) }
        }
    }

    private func report(_ error: Error) {
        DispatchQueue.main.async { self.error = error.localizedDescription }
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: enqueueStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                if allowed { self?.enqueueStart() } else { self?.report(TrackError.cameraDenied) }
            }
        default: report(TrackError.cameraDenied)
        }
    }

    private func enqueueStart() {
        capture.async {
            guard !self.active else { return }
            do { try self.startCamera() } catch { self.report(error) }
        }
    }

    private func startCamera() throws {
        activeLayout = requestedLayout
        if camera == nil { try configure() }
        try applyCaptureFormat()
        guard let path = Bundle.main.path(forResource: "pose_landmarker_lite", ofType: "task") else {
            throw TrackError.noModel
        }
        let options = PoseLandmarkerOptions()
        options.baseOptions.modelAssetPath = path
        options.baseOptions.delegate = .CPU
        options.runningMode = .video
        options.numPoses = 1
        model = try PoseLandmarker(options: options)
        epoch = nil
        lastPoseMS = -1_000_000
        nextPoseMS = nil
        generation += 1
        latestLatency = 0
        reassertedLayout = false
        lastCameraDimensions = nil
        count = 0; callbacks = 0; lost = 0
        statsStart = ProcessInfo.processInfo.systemUptime
        if isIPad {
            let supported = session.isMultitaskingCameraAccessSupported
            if supported { session.isMultitaskingCameraAccessEnabled = true }
            DispatchQueue.main.async { self.multitaskingCamera = supported }
        }
        session.startRunning()
        guard session.isRunning, let connection = output.connection(with: .video) else {
            if session.isRunning { session.stopRunning() }
            throw TrackError.badCapture
        }
        guard Self.applyLayout(activeLayout,to:connection) else {
            session.stopRunning()
            throw TrackError.badCapture
        }
        active = true
        let layout=activeLayout
        DispatchQueue.main.async { self.ready = true; self.captureLayout=layout }
    }

    func setCamera(front: Bool) {
        guard !switchingCamera else { return }
        switchingCamera = true
        capture.async {
            defer { DispatchQueue.main.async { self.switchingCamera = false } }
            let chosen: AVCaptureDevice.Position = front ? .front : .back
            guard self.take == nil, !self.writing, self.labID == nil, self.position != chosen else { return }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: chosen)
                ?? (front ? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) : nil)
            else { self.report(TrackError.noCamera); return }
            let previousPosition = self.position
            let previousFPS = self.requestedCaptureFPS
            let nextFPS = self.format(on: device, rate: previousFPS) != nil ? previousFPS : 30
            guard self.format(on: device, rate: nextFPS) != nil else {
                self.report(TrackError.unsupportedFPS(nextFPS)); return
            }
            let resume = self.active
            self.resetCamera()
            self.position = chosen
            self.requestedCaptureFPS = nextFPS
            do {
                if resume { try self.startCamera() }
                DispatchQueue.main.async {
                    self.frontCamera = front
                    self.captureFPS = nextFPS
                }
            } catch {
                self.resetCamera()
                self.position = previousPosition
                self.requestedCaptureFPS = previousFPS
                if resume {
                    do { try self.startCamera() } catch { self.report(error); return }
                }
                self.report(error)
            }
        }
    }

    private func resetCamera() {
        active = false
        generation += 1
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        if session.outputs.contains(where: { $0 === output }) { session.removeOutput(output) }
        session.inputs.forEach { session.removeInput($0) }
        session.commitConfiguration()
        camera = nil
        model = nil
        DispatchQueue.main.async {
            self.ready = false; self.preview = nil; self.stats = Telemetry()
        }
    }

    private func configure() throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
            ?? (position == .front ? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) : nil)
        else { throw TrackError.noCamera }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input), session.canAddOutput(output)
        else { throw TrackError.badCapture }
        session.sessionPreset = .inputPriority
        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        session.addOutput(output)
        guard let c = output.connection(with: .video), Self.applyLayout(activeLayout,to:c) else {
            session.removeOutput(output); session.removeInput(input)
            throw TrackError.badCapture
        }
        output.setSampleBufferDelegate(self, queue: capture)
        camera = device
    }

    // The captured pixels are rotated before inference, preview and the MOV writer.
    @discardableResult
    static func applyLayout(_ layout: CaptureLayout, to connection: AVCaptureConnection) -> Bool {
        if connection.isVideoOrientationSupported {
            switch layout {
            case .portrait: connection.videoOrientation = .portrait
            case .upsideDown: connection.videoOrientation = .portraitUpsideDown
            case .landscapeLeft: connection.videoOrientation = .landscapeLeft
            case .landscapeRight: connection.videoOrientation = .landscapeRight
            }
        } else if connection.isVideoRotationAngleSupported(CGFloat(layout.angle)) {
            connection.videoRotationAngle = CGFloat(layout.angle)
        } else { return false }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        return true
    }

    func updateInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        let layout: CaptureLayout
        switch orientation {
        case .portrait: layout = .portrait
        case .portraitUpsideDown: layout = .upsideDown
        case .landscapeLeft: layout = .landscapeLeft
        case .landscapeRight: layout = .landscapeRight
        default: return
        }
        capture.async {
            self.requestedLayout=layout
            self.applyRequestedLayoutIfIdle()
        }
    }

    private func applyRequestedLayoutIfIdle() {
        guard active, take == nil, !writing, labID == nil, requestedLayout != activeLayout,
              let c=output.connection(with:.video) else { return }
        let layout=requestedLayout
        session.beginConfiguration()
        let changed=Self.applyLayout(layout,to:c)
        session.commitConfiguration()
        guard changed else { report(TrackError.unexpectedOrientation);return }
        activeLayout=layout
        generation += 1
        lastCameraDimensions=nil
        reassertedLayout=false
        DispatchQueue.main.async { self.captureLayout=layout;self.preview=nil }
    }

    private func format(on camera: AVCaptureDevice, rate: Int) -> AVCaptureDevice.Format? {
        let fps = Double(rate)
        let compatible = camera.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width >= 1280 && d.width <= 1920 && d.height >= 720 && d.height <= 1080 &&
                Int(d.width) * 9 == Int(d.height) * 16 &&
                f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
        }
        return compatible.min { a, b in
            let aa = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let bb = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            if aa.width != bb.width { return aa.width < bb.width }
            return !a.isVideoBinned && b.isVideoBinned
        }
    }

    private func applyCaptureFormat() throws {
        guard let camera else { throw TrackError.noCamera }
        guard let chosen = format(on: camera, rate: requestedCaptureFPS) else {
            throw TrackError.unsupportedFPS(requestedCaptureFPS)
        }
        try camera.lockForConfiguration()
        defer { camera.unlockForConfiguration() }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        camera.activeFormat = chosen
        let duration = CMTime(value: 1, timescale: CMTimeScale(requestedCaptureFPS))
        camera.activeVideoMinFrameDuration = duration
        camera.activeVideoMaxFrameDuration = duration
        guard let c = output.connection(with: .video), Self.applyLayout(activeLayout,to:c) else {
            throw TrackError.badCapture
        }
    }

    func setCaptureRate(_ fps: Int) {
        guard [30, 60, 120].contains(fps) else { return }
        capture.async {
            guard !self.active, self.take == nil, !self.writing else { return }
            self.requestedCaptureFPS = fps
            DispatchQueue.main.async { self.captureFPS = fps }
        }
    }

    func suspend() { suspend(observationReason: .suspended) }

    private func suspend(observationReason: CaptureObservationTap.EndReason) {
        capture.async {
            if self.take != nil { self.finishCurrent(observationReason: observationReason) }
            else if !self.writing { self.finishLab(nil) }
            self.active = false
            self.livePoseTap = nil
            self.sideReleasePreparation = nil
            self.generation += 1
            if self.session.isRunning { self.session.stopRunning() }
            self.model = nil
            DispatchQueue.main.async {
                self.ready = false; self.preview = nil; self.stats = Telemetry()
            }
        }
    }

    func setRate(_ rate: Int) {
        guard [10, 20, 30].contains(rate) else { return }
        capture.async {
            guard self.take == nil, !self.writing else { return }
            self.limit = rate
            self.nextPoseMS = nil
            DispatchQueue.main.async { self.targetFPS = rate }
        }
    }

    private var lastCameraDimensions: (Int,Int)?
    private var labPrepared: Take?
    private var labID: UUID?
    private var labCompletion: ((URL?) -> Void)?

    private var labPreparation: LabWriterPreparation?
    private var labPreparationReply: ((Bool) -> Void)?
    private var labReservation: (CaptureTraceOwner.ReservationScope, CaptureTraceSessionPump)?

    private func replyPrepared() {
        guard labPreparation?.canArm == true, let reply = labPreparationReply else { return }
        labPreparationReply = nil
        DispatchQueue.main.async { reply(true) }
    }

    func labCommit(id: UUID, accepted: @escaping (Bool) -> Void) {
        capture.async {
            let allowed = self.labID == id && self.active
                && self.labPreparation?.commit(now: LabClock.now) == true
            DispatchQueue.main.async { accepted(allowed) }
        }
    }

    func labStart(id: UUID, due: Double, requiresCommit: Bool = false, reservation: CaptureTraceOwner.ReservationScope? = nil,
                  makeProbePump: (() throws -> CaptureTraceSessionPump)? = nil, mode: LabRecordingMode? = nil,
                  accepted: @escaping (Bool) -> Void, completed: @escaping (URL?) -> Void) {
        capture.async {
            let wait = due - LabClock.now
            guard self.active, self.take == nil, !self.writing, self.labID == nil, wait.isFinite, wait > 0.25, wait <= 5,
                  reservation == nil || (reservation?.session == id && (makeProbePump != nil || self.nextObservation != nil)),
                  makeProbePump == nil || (LabBuildScope.diagnostics && requiresCommit && reservation != nil),
                  mode != .countUp || (!LabBuildScope.diagnostics && makeProbePump == nil && reservation == nil
                      && self.livePoseTap?.request.recordingID == id),
                  (mode == .countUpEvidence) == LabBuildScope.countUpVerification,
                  mode != .countUpEvidence || (requiresCommit && makeProbePump == nil && reservation == nil),
                  let (width, height) = self.lastCameraDimensions else {
                DispatchQueue.main.async { accepted(false) }; return
            }
            let diagnosticMovie: DiagnosticMovieLimit?
            if makeProbePump != nil || mode == .countUpEvidence {
                let duration = mode == .countUpEvidence ? EvidenceRecordingPolicy.duration : LabDiagnosticSourceGate.recordingSeconds
                guard let window = DiagnosticCaptureWindow(start: due, duration: duration),
                      let limit = DiagnosticMovieLimit(window: window, captureClock: self.session.synchronizationClock) else {
                    DispatchQueue.main.async { accepted(false) }; return
                }
                diagnosticMovie = limit
            } else {
                diagnosticMovie = nil
            }
            let prepared: Take
            do {
                let destination = mode == .countUpEvidence ? try self.prepareEvidenceRoot() : self.root
                prepared = try Take(root: destination, targetFPS: self.limit, captureFPS: self.requestedCaptureFPS,
                                    cameraPosition: self.position == .front ? "front" : "back", plannedStart: due,
                                    coordinateSpace: self.activeLayout.coordinateSpace, orientation: self.activeLayout.rawValue,
                                    diagnosticMovie: diagnosticMovie, evidenceRecording: mode == .countUpEvidence)
            } catch {
                DispatchQueue.main.async { accepted(false) }
                self.report(error); return
            }
            if mode == .countUpEvidence {
                prepared.onEvidenceStorageFailure = { [weak self, weak prepared] in
                    guard let capture = self?.capture else { return }
                    capture.async { [weak self, weak prepared] in
                        guard let self, let prepared, self.take === prepared else { return }
                        self.finishCurrent()
                    }
                }
            }
            let preparation = LabWriterPreparation(due: due, requiresCommit: requiresCommit, observationRequired: reservation != nil)
            self.labID = id
            self.labPrepared = prepared
            self.labPreparation = preparation
            self.labPreparationReply = accepted
            self.labCompletion = completed
            prepared.prewarm(width: width, height: height) { result in
                self.capture.async {
                    guard self.labID == id, self.labPreparation?.token == preparation.token,
                          self.labPrepared === prepared, self.labPreparationReply != nil else { return }
                    let succeeded: Bool
                    switch result {
                    case .success: succeeded = true
                    case .failure(let error): self.report(error); succeeded = false
                    }
                    guard self.active, self.labPreparation?.finish(token: preparation.token, succeeded: succeeded, now: LabClock.now) == true else {
                        self.finishLab(nil); return
                    }
                    guard let reservation else { self.replyPrepared(); return }
                    let pump: CaptureTraceSessionPump
                    if let makeProbePump {
                        do {
                            pump = try makeProbePump()
                            self.loadObservationEstimatorRevision()
                        } catch { self.finishLab(nil); return }
                    } else {
                        guard let armed = self.nextObservation else { self.finishLab(nil); return }
                        pump = armed
                    }
                    self.labReservation = (reservation, pump)
                    pump.reserve(reservation) { result in
                        self.capture.async {
                            guard self.labPreparation?.token == preparation.token, self.labReservation?.0 == reservation,
                                  self.labPrepared === prepared, self.labPreparationReply != nil else { return }
                            guard case .success = result, self.active,
                                  self.labPreparation?.confirmObservation(token: preparation.token, now: LabClock.now) == true else {
                                self.finishLab(nil); return
                            }
                            self.replyPrepared()
                        }
                    }
                }
            }
            self.capture.asyncAfter(deadline: .now() + max(0, preparation.deadline - LabClock.now)) {
                guard self.labPreparation?.token == preparation.token, self.labPreparationReply != nil else { return }
                self.finishLab(nil)
            }
            self.capture.asyncAfter(deadline: .now() + max(0, due - LabClock.now)) {
                guard self.labPreparation?.token == preparation.token else { return }
                guard self.labPreparation?.canStart == true, self.active, self.take == nil, !self.writing,
                      self.labPrepared === prepared else {
                    self.finishLab(nil); return
                }
                self.labPrepared = nil
                self.take = prepared
                if mode == nil { self.beginObservation(session: id, prepared: self.labReservation) }
                self.labReservation = nil
                DispatchQueue.main.async { self.recording = true }
                let stopAfter: Double
                if let window = prepared.diagnosticWindow {
                    stopAfter = max(0, window.end_host_s_exclusive - LabClock.now)
                    if mode == .countUpEvidence { self.monitorEvidence(prepared) }
                } else {
                    stopAfter = mode != nil ? LabRecordingMode.countUpWriterLimitSeconds : 30
                }
                self.capture.asyncAfter(deadline: .now() + stopAfter) {
                    guard self.labPreparation?.token == preparation.token else { return }
                    self.finishCurrent(observationReason: makeProbePump == nil ? .durationLimit : .requested)
                }
            }
        }
    }

    private func monitorEvidence(_ evidence: Take) {
        guard take === evidence else { return }
        evidence.pollEvidenceStorage()
        capture.asyncAfter(deadline: .now() + 1) { [weak self, weak evidence] in
            if let self, let evidence { self.monitorEvidence(evidence) }
        }
    }

    func labStop(id: UUID, reason: CaptureObservationTap.EndReason = .requested) {
        capture.async {
            guard self.labID == id else { return }
            if self.take != nil { self.finishCurrent(observationReason: reason) } else if !self.writing { self.finishLab(nil) }
        }
    }

    func labCancelPreparation(id: UUID) {
        capture.async {
            guard self.labID == id, self.labPrepared != nil else { return }
            self.finishLab(nil)
        }
    }

    private func finishLab(_ url: URL?) {
        let reply = labPreparationReply
        let callback = labCompletion
        if labID == livePoseTap?.request.recordingID { livePoseTap = nil }
        if let (scope, pump) = labReservation { pump.cancelReservation(scope) }
        labReservation = nil
        labPrepared?.abort(); labPrepared = nil
        labID = nil; labCompletion = nil; labPreparation = nil; labPreparationReply = nil
        if let reply { DispatchQueue.main.async { reply(false) } }
        else if let callback { DispatchQueue.main.async { callback(url) } }
        capture.async { self.applyRequestedLayoutIfIdle() }
    }

    func beginRecording() {
        capture.async {
            guard !LabBuildScope.countUpVerification, self.active, self.take == nil, !self.writing, self.labID == nil else { return }
            do {
                self.take = try Take(root: self.root, targetFPS: self.limit, captureFPS: self.requestedCaptureFPS, cameraPosition: self.position == .front ? "front" : "back",
                                     coordinateSpace:self.activeLayout.coordinateSpace,orientation:self.activeLayout.rawValue)
                self.beginObservation()
                DispatchQueue.main.async { self.recording = true }
            } catch { self.report(error) }
        }
    }

    func endRecording() { capture.async { self.finishCurrent() } }

    private func finishCurrent(observationReason: CaptureObservationTap.EndReason = .requested) {
        guard let take else { return }
        let observation = activeObservation
        activeObservation = nil
        observation?.tap.end(observationReason)
        self.take = nil
        writing = true
        DispatchQueue.main.async { self.recording = false; self.saving = true }
        take.finish(reason: observationReason) { result in
            self.capture.async {
                self.writing = false
                switch result {
                case .success(let url):
                    observation?.pump.recordingFinished(success: true)
                    self.finishLab(url)
                case .failure:
                    observation?.pump.recordingFinished(success: false)
                    self.finishLab(nil)
                }
                DispatchQueue.main.async {
                    self.saving = false
                    self.refresh()
                    if case .failure(let error) = result { self.error = error.localizedDescription }
                }
            }
        }
    }

    private func observationStamp(_ buffer: CMSampleBuffer, host: Double?, includeImageBasis: Bool = false) -> CaptureObservationTap.Stamp {
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        let native: CaptureObservationTap.NativeTime? =
            pts.isNumeric && pts.timescale > 0 ? .init(value: pts.value, scale: pts.timescale, epoch: pts.epoch) : nil
        var basis: CaptureObservationTap.ImageBasis?
        if includeImageBasis, let pixel = CMSampleBufferGetImageBuffer(buffer), let revision = observationEstimatorRevision {
            // MPImage(sampleBuffer:) passes these very pixels to inference with .up.
            // Do not infer physical mirror/orientation from mutable connection state.
            basis = .init(version: 1, width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel),
                          inputOrientation: "up", mirrored: nil, space: "mediapipe-normalized-input-xy",
                          estimatorRevision: revision)
        }
        return .init(native: native, sourceHostSeconds: host,
                     imageBasis: basis)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, connection === self.output.connection(with: .video) else { return }
        lost += 1
        let tap = captureObservationTap
        let host = LabClock.captureHostTime(sampleBuffer.presentationTimeStamp, clock: session.synchronizationClock)
        guard take?.admitCapture(host: host, observations: tap) != false else { return }
        let reason = CMGetAttachment(sampleBuffer,key:kCMSampleBufferAttachmentKey_DroppedFrameReason,attachmentModeOut:nil) as? String ?? "unknown"
        take?.noteDrop(reason)
        if let live = recordingLivePoseTap, !connection.isVideoMirrored,
           let slot = live.reserve(observationStamp(sampleBuffer, host: host), callbackSeconds: LabClock.now, dropped: true) {
            let knownDrop = reason == kCMSampleBufferDroppedFrameReason_FrameWasLate as String
                || reason == kCMSampleBufferDroppedFrameReason_OutOfBuffers as String
            live.offer(slot.finish(knownDrop ? .physicalDrop : .indeterminate(.unknownCaptureDiscontinuity)))
        }
        if take != nil, let tap {
            let stamp = observationStamp(sampleBuffer, host: host)
            if reason == kCMSampleBufferDroppedFrameReason_FrameWasLate as String
                || reason == kCMSampleBufferDroppedFrameReason_OutOfBuffers as String {
                tap.resolve(tap.reserve(stamp), as: .physicalDrop)
            } else {
                tap.markUncertain(stamp, .unknownCaptureDiscontinuity)
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, connection === self.output.connection(with: .video) else { return }
        let callbackHost = LabClock.now
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let host = LabClock.captureHostTime(pts, clock: session.synchronizationClock)
        let tap = take == nil ? nil : captureObservationTap
        guard take?.admitCapture(host: host, observations: tap) != false else { return }
        take?.noteRawCallback(host:callbackHost)
        let observation = tap?.reserve(observationStamp(sampleBuffer, host: host, includeImageBasis: true))
        guard let model, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            tap?.resolve(observation, as: .indeterminate(.malformedCapture))
            return
        }
        guard pts.isNumeric else {
            tap?.resolve(observation, as: .indeterminate(.malformedCapture))
            return
        }
        count += 1
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        // Reject queued buffers with dimensions inconsistent with this capture orientation.
        if !activeLayout.matches(width:width,height:height) {
            tap?.resolve(observation, as: .indeterminate(.orientationRejected))
            take?.noteOrientationRejection()
            if !reassertedLayout {
                reassertedLayout = true
                Self.applyLayout(activeLayout,to:connection)
                capture.asyncAfter(deadline: .now() + .milliseconds(800)) { [weak self, generation] in
                    guard let self, self.active, self.generation == generation, self.reassertedLayout else { return }
                    self.report(TrackError.unexpectedOrientation)
                    self.suspend()
                }
            }
            return
        }
        reassertedLayout = false
        lastCameraDimensions = (width,height)
        let capturedTake = take
        let live = !connection.isVideoMirrored ? recordingLivePoseTap : nil
        let liveStamp = CaptureObservationTap.Stamp(
            native: .init(value: pts.value, scale: pts.timescale, epoch: pts.epoch),
            sourceHostSeconds: host,
            imageBasis: .init(version: 1, width: width, height: height, inputOrientation: "up",
                mirrored: false, space: "mediapipe-normalized-input-xy",
                estimatorRevision: LivePoseStream.estimatorRevision))
        let liveFrame = live?.reserve(liveStamp, callbackSeconds: callbackHost)
        let sideRaster = liveFrame == nil ? nil : live?.sideRaster
        let ticket = capturedTake?.offerVideo(sampleBuffer,pts:pts,width:width,height:height,
                                               hostPTS:host,callbackHost:callbackHost)
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - statsStart
        if elapsed >= 1 {
            let snapshot = Telemetry(camera: Double(count) / elapsed, pose: Double(callbacks) / elapsed,
                                     drops: lost, latency: latestLatency)
            DispatchQueue.main.async { self.stats = snapshot }
            count = 0; callbacks = 0; lost = 0; statsStart = now
        }
        if epoch == nil { epoch = pts }
        guard let epoch else {
            tap?.resolve(observation, as: .indeterminate(.malformedCapture))
            return
        }
        let ms = Int((CMTimeSubtract(pts, epoch).seconds * 1000).rounded())
        let step = 1000 / Double(liveFrame == nil ? limit : LivePoseStream.framesPerSecond)
        let due = nextPoseMS ?? Double(ms)
        guard ms > lastPoseMS, liveFrame != nil || Double(ms) + 1 >= due else {
            if let liveFrame { live?.offer(liveFrame.finish(.intentionalSkip)) }
            tap?.resolve(observation, as: .intentionalSkip)
            return
        }
        let missed = max(0, floor((Double(ms) - due + 1) / step))
        nextPoseMS = due + (missed + 1) * step
        lastPoseMS = ms
        guard !inFlight else {
            if let liveFrame { live?.offer(liveFrame.finish(.busySkip)) }
            tap?.resolve(observation, as: .busySkip)
            take?.info.pose_busy_skips += 1
            return
        }
        inFlight = true
        let currentGeneration = generation
        capturedTake?.info.pose_attempts += 1
        let renderPreview = live == nil || host.map { live?.shouldRenderPreview(captureSeconds: $0) == true } == true
        inference.async {
            let inferenceStarted = LabClock.now
            let start = ProcessInfo.processInfo.systemUptime
            let outcome: Result<([Joint], CaptureObservationTap.BodyClassification?), Error> = Result {
                let image = try MPImage(sampleBuffer: sampleBuffer)
                let detected = try model.detect(videoFrame: image, timestampInMilliseconds: ms)
                let raw = detected.landmarks.first ?? []
                let joints: [Joint] = raw.enumerated().compactMap { i, j in
                    guard j.x.isFinite, j.y.isFinite, j.z.isFinite else { return nil }
                    let v = j.visibility?.floatValue
                    let p = j.presence?.floatValue
                    return Joint(i: i, x: j.x, y: j.y, z: j.z,
                                 visibility: v.flatMap { $0.isFinite ? $0 : nil },
                                 presence: p.flatMap { $0.isFinite ? $0 : nil })
                }
                let classification = observation == nil && liveFrame == nil ? nil :
                    CaptureObservationTap.classify(rawCount: raw.count, validCount: joints.count)
                return (joints.count == 33 ? joints : [], classification)
            }
            let inferenceFinished = LabClock.now
            let sidePixels = sideRaster.flatMap { SideReleaseDetector.Pixels.copyBGRA(pixel, area: $0.area, setup: $0.setup) }
            let latency = (ProcessInfo.processInfo.systemUptime - start) * 1000
            if let liveFrame {
                let disposition: CaptureObservationTap.Disposition
                switch outcome {
                case .success(let (points, .pose)):
                    disposition = .pose(points.filter { (11...16).contains($0.i) }.map {
                        .init(index: $0.i, x: $0.x, y: $0.y, z: $0.z, visibility: $0.visibility, presence: $0.presence)
                    })
                case .success((_, .noBody)): disposition = .noBody
                case .success: disposition = .invalidLandmarks
                case .failure: disposition = .estimatorError
                }
                live?.offer(liveFrame.finish(disposition, inference: inferenceStarted...inferenceFinished))
            }
            // The ordinary preview keeps using the exact buffer sent to BlazePose.
            let previewImage: CGImage?
            if renderPreview {
                let src = CIImage(cvPixelBuffer: pixel)
                let scale = min(1.0, 480.0 / src.extent.width)
                let scaled = src.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                previewImage = self.previewRenderer.createCGImage(scaled, from: scaled.extent.integral)
            } else {
                previewImage = nil
            }
            self.capture.async {
                self.inFlight = false
                if let live, self.recordingLivePoseTap === live, let sidePixels {
                    let landmarks: [SideReleaseDetector.Landmark]
                    if case .success(let (points, .pose)) = outcome {
                        landmarks = points.map {
                            .init(index: $0.i, x: $0.x, y: $0.y, z: $0.z, visibility: $0.visibility, presence: $0.presence)
                        }
                    } else { landmarks = [] }
                    live.observeSide(stamp: liveStamp, pixels: sidePixels, landmarks: landmarks)
                }
                guard self.active, self.generation == currentGeneration else { return }
                self.latestLatency = latency
                switch outcome {
                case .success(let (points, classification)):
                    switch classification {
                    case .pose:
                        tap?.resolve(observation, as: .pose(points.map {
                            .init(index: $0.i, x: $0.x, y: $0.y, z: $0.z, visibility: $0.visibility, presence: $0.presence)
                        }))
                    case .noBody: tap?.resolve(observation, as: .noBody)
                    case .invalidLandmarks: tap?.resolve(observation, as: .invalidLandmarks)
                    case nil: break
                    }
                    self.callbacks += 1
                    if let capturedTake, self.take === capturedTake, let ticket {
                        capturedTake.appendPose(points,latency:latency,ticket:ticket)
                    }
                    if renderPreview {
                        DispatchQueue.main.async {
                            self.preview = previewImage.map { AlignedPreview(image: $0, joints: points,captureHostS:host) }
                        }
                    }
                case .failure(let error):
                    tap?.resolve(observation, as: .estimatorError)
                    if let capturedTake, self.take === capturedTake { capturedTake.info.pose_errors += 1 }
                    if renderPreview {
                        DispatchQueue.main.async {
                            self.preview = previewImage.map { AlignedPreview(image: $0, joints: [],captureHostS:host) }
                        }
                    }
                    if self.callbacks == 0 { self.report(error) }
                }
            }
        }
    }
}
