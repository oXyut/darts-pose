import AVFoundation
import Combine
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
    let coordinate_space = "normalized_unmirrored_portrait"
    let start_utc: Date
    let target_pose_fps, width, height: Int
    var camera_frames = 0
    var camera_dropped = 0
    var video_frames = 0
    var video_dropped = 0
    var pose_attempts = 0
    var pose_errors = 0
    var pose_rows = 0
    var pose_detected = 0
    var last_video_ms = 0
}
struct Telemetry {
    var camera = 0.0
    var pose = 0.0
    var drops = 0
    var latency = 0.0
}
enum TrackError: LocalizedError {
    case noCamera, cameraDenied, noModel, badCapture, noFrames, writer(String), interrupted
    var errorDescription: String? {
        switch self {
        case .noCamera: return "背面カメラが見つかりません。iPhone実機で実行してください。"
        case .cameraDenied: return "設定でPoseTrackのカメラアクセスを許可してください。"
        case .noModel: return "モデルがありません。Macで tools/fetch-model.sh を実行して再ビルドしてください。"
        case .badCapture: return "カメラを構成できませんでした。"
        case .noFrames: return "録画フレームがありません。少し待ってから停止してください。"
        case .writer(let reason): return "保存に失敗: \(reason)"
        case .interrupted: return "カメラが中断されました。"
        }
    }
}

final class Pipeline: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    @Published private(set) var ready = false
    @Published private(set) var recording = false
    @Published private(set) var saving = false
    @Published private(set) var joints: [Joint] = []
    @Published private(set) var frameSize = CGSize(width: 720, height: 1280)
    @Published private(set) var stats = Telemetry()
    @Published private(set) var runs: [URL] = []
    @Published var error: String?
    @Published private(set) var targetFPS = 20

    // The capture callbacks and all capture/recording mutations use this queue.
    private let capture = DispatchQueue(label: "pose.capture", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()
    private var model: PoseLandmarker?
    private var take: Take?
    private var configured = false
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
    private let root = URL.documentsDirectory.appendingPathComponent("PoseTrack", isDirectory: true)

    override init() {
        super.init()
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(cameraInterrupted),
            name: AVCaptureSession.wasInterruptedNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(cameraInterrupted),
            name: AVCaptureSession.runtimeErrorNotification, object: session)
    }

    @objc private func cameraInterrupted(_ notification: Notification) {
        report(TrackError.interrupted); suspend()
    }

    func refresh() {
        let all = (try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        runs = all.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("run.json").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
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
            do {
                if self.active { return }
                if !self.configured { try self.configure() }
                guard let path = Bundle.main.path(forResource: "pose_landmarker_lite", ofType: "task") else {
                    throw TrackError.noModel
                }
                let options = PoseLandmarkerOptions()
                options.baseOptions.modelAssetPath = path
                options.baseOptions.delegate = .CPU
                options.runningMode = .video
                options.numPoses = 1
                self.model = try PoseLandmarker(options: options)
                self.epoch = nil
                self.lastPoseMS = -1_000_000
                self.nextPoseMS = nil
                self.count = 0; self.callbacks = 0; self.lost = 0
                self.statsStart = ProcessInfo.processInfo.systemUptime
                self.session.startRunning()
                guard self.session.isRunning else { throw TrackError.badCapture }
                self.active = true
                DispatchQueue.main.async { self.ready = true }
            } catch { self.report(error) }
        }
    }

    private func configure() throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        else { throw TrackError.noCamera }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canSetSessionPreset(.hd1280x720), session.canAddInput(input), session.canAddOutput(output)
        else { throw TrackError.badCapture }
        session.sessionPreset = .hd1280x720
        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        session.addOutput(output)
        guard let c = output.connection(with: .video), c.isVideoRotationAngleSupported(90) else {
            session.removeOutput(output); session.removeInput(input)
            throw TrackError.badCapture
        }
        c.videoRotationAngle = 90
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
        output.setSampleBufferDelegate(self, queue: capture)
        configured = true
    }

    func suspend() {
        capture.async {
            if self.take != nil { self.finishCurrent() }
            self.active = false
            if self.session.isRunning { self.session.stopRunning() }
            self.model = nil
            DispatchQueue.main.async {
                self.ready = false; self.joints = []; self.stats = Telemetry()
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

    func beginRecording() {
        capture.async {
            guard self.active, self.take == nil, !self.writing else { return }
            do {
                self.take = try Take(root: self.root, targetFPS: self.limit)
                DispatchQueue.main.async { self.recording = true }
            } catch { self.report(error) }
        }
    }

    func endRecording() { capture.async { self.finishCurrent() } }

    private func finishCurrent() {
        guard let take else { return }
        self.take = nil
        writing = true
        DispatchQueue.main.async { self.recording = false; self.saving = true }
        take.finish { result in
            self.capture.async {
                self.writing = false
                DispatchQueue.main.async {
                    self.saving = false
                    self.refresh()
                    if case .failure(let error) = result { self.error = error.localizedDescription }
                }
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active else { return }
        lost += 1
        take?.info.camera_dropped += 1
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, let model, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric else { return }
        count += 1
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        let current = take
        var videoT: Int?
        if let current {
            do { videoT = try current.appendVideo(sampleBuffer, pts: pts, width: width, height: height) }
            catch {
                take = nil
                current.abort()
                DispatchQueue.main.async { self.recording = false }
                report(error)
            }
        }
        if epoch == nil { epoch = pts }
        guard let epoch else { return }
        let ms = Int((CMTimeSubtract(pts, epoch).seconds * 1000).rounded())
        // Follow a time grid, rather than rounding 20 Hz down to 15 Hz on a 30 Hz camera.
        let step = 1000 / Double(limit)
        let due = nextPoseMS ?? Double(ms)
        guard ms > lastPoseMS, Double(ms) + 1 >= due else { return }
        let missed = max(0, floor((Double(ms) - due + 1) / step))
        nextPoseMS = due + (missed + 1) * step
        lastPoseMS = ms
        let start = ProcessInfo.processInfo.systemUptime
        var result: [Joint] = []
        var succeeded = false
        if let current, take === current { current.info.pose_attempts += 1 }
        do {
            let image = try MPImage(sampleBuffer: sampleBuffer)
            let detected = try model.detect(videoFrame: image, timestampInMilliseconds: ms)
            result = (detected.landmarks.first ?? []).enumerated().compactMap { i, j in
                guard j.x.isFinite, j.y.isFinite, j.z.isFinite else { return nil }
                let v = j.visibility?.floatValue
                let p = j.presence?.floatValue
                return Joint(i: i, x: j.x, y: j.y, z: j.z,
                             visibility: v.flatMap { $0.isFinite ? $0 : nil },
                             presence: p.flatMap { $0.isFinite ? $0 : nil })
            }
            if result.count != 33 { result = [] }
            succeeded = true
        } catch {
            if let current, take === current { current.info.pose_errors += 1 }
            if callbacks == 0 { report(error) }
        }
        let now = ProcessInfo.processInfo.systemUptime
        let latency = (now - start) * 1000
        if succeeded {
            callbacks += 1
            if let current, take === current, let videoT {
                do { try current.appendPose(PoseFrame(t_ms: videoT, inference_ms: latency, joints: result)) }
                catch {
                    take = nil
                    current.abort()
                    DispatchQueue.main.async { self.recording = false }
                    report(error)
                }
            }
        }
        let snapshot: Telemetry?
        let elapsed = now - statsStart
        if elapsed >= 1 {
            snapshot = Telemetry(camera: Double(count) / elapsed, pose: Double(callbacks) / elapsed,
                                 drops: lost, latency: latency)
            count = 0; callbacks = 0; lost = 0; statsStart = now
        } else { snapshot = nil }
        let points = result
        DispatchQueue.main.async {
            self.frameSize = CGSize(width: width, height: height)
            self.joints = points
            if let snapshot { self.stats = snapshot }
        }
    }
}
