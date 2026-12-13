import AVFoundation
import Foundation

// Coordinates are emitted only for frames that were accepted by the video writer.
// The ticket is populated and read exclusively on the serial writer queue.
final class FrameTicket {
    fileprivate var videoMS: Int?
}

struct CaptureTiming: Codable {
    var requested_start_host_s: Double?
    var first_saved_frame_host_s: Double?
    var last_saved_frame_host_s: Double?
    var first_saved_frame_native_s: Double?
    var last_saved_frame_native_s: Double?
    var first_camera_callback_host_s: Double?
    var first_raw_callback_host_s: Double?
    var raw_callbacks: Int? = 0
    var orientation_rejected_callbacks: Int? = 0
    var max_raw_callback_gap_ms: Double? = 0
    var writer_prepare_wall_ms: Double?
    var first_append_wall_ms: Double?
    var max_append_wall_ms = 0.0
    var max_capture_pts_gap_ms = 0.0
    var max_capture_callback_gap_ms = 0.0
    var max_saved_pts_gap_ms = 0.0
    var writer_queue_drops = 0
    var writer_not_ready_drops = 0
    var camera_drop_reasons = [String:Int]()
    var diagnostic_capture: DiagnosticCaptureTiming?
}


final class Take {
    // Mutated only on Pipeline's capture queue, then copied when finishing.
    var info: RunInfo
    private var captureTiming: CaptureTiming
    private let diagnosticMovie: DiagnosticMovieLimit?
    var diagnosticWindow: DiagnosticCaptureWindow? { diagnosticMovie?.window }
    private var lastSampleDuration = CMTime.invalid
    private var lastRawCallback: Double?
    private var lastCapturePTS: Double?
    private var lastCaptureCallback: Double?
    private let staging: URL
    private let destination: URL
    private let poseFile: FileHandle
    private let encoder = JSONEncoder()
    private let io: DispatchQueue
    private let capacity = DispatchSemaphore(value:2)
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstPTS: CMTime?
    private var lastPTS: CMTime?
    private var writerWidth = 0
    private var writerHeight = 0
    private var acceptedFrames = 0
    private var rejectedFrames = 0
    private var poseRows = 0
    private var poseDetected = 0
    private var lastVideoMS = 0
    private var writerTiming = CaptureTiming()
    private var failure: Error?
    private var closed = false

    init(root: URL, targetFPS: Int, captureFPS: Int, cameraPosition: String, plannedStart: Double? = nil,
         coordinateSpace: String = "normalized_unmirrored_portrait", orientation: String? = nil,
         diagnosticMovie: DiagnosticMovieLimit? = nil,
         writerQueue: DispatchQueue = DispatchQueue(label:"posetrack.writer",qos:.userInitiated)) throws {
        io = writerQueue
        self.diagnosticMovie = diagnosticMovie
        guard diagnosticMovie == nil || diagnosticMovie?.window.start_host_s == plannedStart else { throw TrackError.badCapture }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let now = Date()
        let date = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let name = date + "_" + UUID().uuidString
        let temp = root.appendingPathComponent("." + name, isDirectory: true)
        let final = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        let file = temp.appendingPathComponent("landmarks.ndjson")
        do {
            try Data().write(to: file)
            poseFile = try FileHandle(forWritingTo: file)
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        staging = temp
        destination = final
        captureTiming = CaptureTiming(requested_start_host_s: plannedStart)
        captureTiming.diagnostic_capture = diagnosticMovie.map { DiagnosticCaptureTiming(window: $0.window) }
        info = RunInfo(camera_position: cameraPosition, start_utc: now, target_pose_fps: targetFPS, requested_capture_fps: captureFPS, width: 0, height: 0)
        info.coordinate_space = coordinateSpace
        info.capture_orientation = orientation
    }

    func prewarm(width: Int, height: Int, completion: @escaping (Result<Void, Error>) -> Void = { _ in }) {
        io.async {
            do {
                if let failure = self.failure { throw failure }
                guard !self.closed else { throw TrackError.badCapture }
                try self.prepareWriter(width: width, height: height)
                completion(.success(()))
            } catch {
                self.failure = error
                completion(.failure(error))
            }
        }
    }

    private func prepareWriter(width: Int,height: Int) throws {
        if writer != nil { return }
        let before = LabClock.now
        defer { writerTiming.writer_prepare_wall_ms = (LabClock.now-before)*1000 }
        let w = try AVAssetWriter(outputURL: staging.appendingPathComponent("video.mov"), fileType: .mov)
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        i.expectsMediaDataInRealTime = true
        if diagnosticMovie != nil {
            w.movieTimeScale = DiagnosticMovieLimit.timescale
            i.mediaTimeScale = DiagnosticMovieLimit.timescale
        }
        guard w.canAdd(i) else { throw TrackError.writer("エンコーダを追加できません。") }
        w.add(i)
        guard w.startWriting() else { throw w.error ?? TrackError.writer("開始できません。") }
        writer = w; input = i; writerWidth = width; writerHeight = height
    }

    /// Called once per delivered or dropped frame, before video, inference,
    /// persisted drop counters or observation slots can see it.
    func admitCapture(host: Double?, observations: CaptureObservationTap?) -> Bool {
        guard let position = captureTiming.diagnostic_capture?.classify(host) else { return true }
        if position == .unmapped { observations?.noteUnmappedDiagnosticTimestamp() }
        return position == .inside
    }

    func noteRawCallback(host: Double) {
        captureTiming.raw_callbacks = (captureTiming.raw_callbacks ?? 0) + 1
        if captureTiming.first_raw_callback_host_s == nil { captureTiming.first_raw_callback_host_s = host }
        if let prior = lastRawCallback {
            captureTiming.max_raw_callback_gap_ms = max(captureTiming.max_raw_callback_gap_ms ?? 0,(host-prior)*1000)
        }
        lastRawCallback = host
    }

    func noteOrientationRejection() {
        captureTiming.orientation_rejected_callbacks = (captureTiming.orientation_rejected_callbacks ?? 0) + 1
    }

    func noteDrop(_ reason: String) {
        info.camera_dropped += 1
        captureTiming.camera_drop_reasons[reason,default:0] += 1
    }

    func offerVideo(_ sample: CMSampleBuffer, pts: CMTime, width: Int, height: Int, hostPTS: Double?, callbackHost: Double) -> FrameTicket? {
        if let diagnosticMovie,
           diagnosticMovie.window.position(of: hostPTS) != .inside || !diagnosticMovie.admits(pts) { return nil }
        info.camera_frames += 1
        if captureTiming.first_camera_callback_host_s == nil { captureTiming.first_camera_callback_host_s = callbackHost }
        if let prior = lastCaptureCallback { captureTiming.max_capture_callback_gap_ms = max(captureTiming.max_capture_callback_gap_ms,(callbackHost-prior)*1000) }
        if let prior = lastCapturePTS { captureTiming.max_capture_pts_gap_ms = max(captureTiming.max_capture_pts_gap_ms,(pts.seconds-prior)*1000) }
        lastCaptureCallback = callbackHost; lastCapturePTS = pts.seconds
        guard capacity.wait(timeout:.now()) == .success else {
            captureTiming.writer_queue_drops += 1
            return nil
        }
        let ticket = FrameTicket()
        io.async {
            defer { self.capacity.signal() }
            guard self.failure == nil else { self.rejectedFrames += 1; return }
            do { try self.appendVideo(sample,ticket:ticket,pts:pts,width:width,height:height,hostPTS:hostPTS) }
            catch { self.failure = error; self.rejectedFrames += 1 }
        }
        return ticket
    }

    private func appendVideo(_ sample: CMSampleBuffer,ticket: FrameTicket,pts: CMTime,width: Int,height: Int,hostPTS: Double?) throws {
        try prepareWriter(width:width,height:height)
        guard let writer, let input, width == writerWidth, height == writerHeight else { throw TrackError.badCapture }
        guard writer.status == .writing else { throw writer.error ?? TrackError.writer("書き込み状態が無効です。") }
        guard input.isReadyForMoreMediaData, lastPTS.map({ CMTimeCompare(pts,$0)>0 }) ?? true else {
            writerTiming.writer_not_ready_drops += 1
            rejectedFrames += 1
            return
        }
        if firstPTS == nil { writer.startSession(atSourceTime:pts) }
        let now = LabClock.now
        guard input.append(sample) else { throw writer.error ?? TrackError.writer("フレームを保存できません。") }
        let elapsed = (LabClock.now-now)*1000
        writerTiming.max_append_wall_ms = max(writerTiming.max_append_wall_ms,elapsed)
        if firstPTS == nil {
            firstPTS = pts
            writerTiming.first_saved_frame_host_s = hostPTS
            writerTiming.first_saved_frame_native_s = pts.seconds
            writerTiming.first_append_wall_ms = elapsed
        }
        if let prior = lastPTS { writerTiming.max_saved_pts_gap_ms = max(writerTiming.max_saved_pts_gap_ms,CMTimeSubtract(pts,prior).seconds*1000) }
        lastPTS = pts
        if diagnosticMovie != nil { lastSampleDuration = sample.duration }
        writerTiming.last_saved_frame_host_s = hostPTS
        writerTiming.last_saved_frame_native_s = pts.seconds
        let ms = Int((CMTimeSubtract(pts,firstPTS!).seconds*1000).rounded())
        ticket.videoMS = ms
        lastVideoMS = ms
        acceptedFrames += 1
    }

    func appendPose(_ joints: [Joint], latency: Double,ticket: FrameTicket) {
        io.async {
            guard self.failure == nil, let ms = ticket.videoMS else { return }
            do {
                var data = try self.encoder.encode(PoseFrame(t_ms:ms,inference_ms:latency,joints:joints))
                data.append(0x0A)
                try self.poseFile.write(contentsOf:data)
                self.poseRows += 1
                if !joints.isEmpty { self.poseDetected += 1 }
            } catch { self.failure = error }
        }
    }

    func finish(_ complete: @escaping (Result<URL, Error>) -> Void) {
        let base = info
        let baseTiming = captureTiming
        io.async {
            self.closePose()
            if let failure = self.failure { self.removeStaging(); complete(.failure(failure)); return }
            guard let writer = self.writer, let input = self.input, self.acceptedFrames > 0 else {
                self.removeStaging()
                if (baseTiming.diagnostic_capture?.rejected_unmapped ?? 0) > 0 {
                    complete(.failure(TrackError.writer("診断フレームの捕捉時刻を変換できず、動画を保存できませんでした。")))
                } else {
                    complete(.failure(TrackError.noFrames))
                }
                return
            }
            var final = RunInfo(camera_position:base.camera_position,start_utc:base.start_utc,
                                target_pose_fps:base.target_pose_fps,requested_capture_fps:base.requested_capture_fps,
                                width:self.writerWidth,height:self.writerHeight,
                                pose_busy_skips:base.pose_busy_skips,camera_frames:base.camera_frames,camera_dropped:base.camera_dropped,
                                video_frames:self.acceptedFrames,video_dropped:self.rejectedFrames + baseTiming.writer_queue_drops,
                                pose_attempts:base.pose_attempts,pose_errors:base.pose_errors,pose_rows:self.poseRows,
                                pose_detected:self.poseDetected,last_video_ms:self.lastVideoMS)
            final.coordinate_space = base.coordinate_space
            final.capture_orientation = base.capture_orientation
            var timing = baseTiming
            timing.first_saved_frame_host_s = self.writerTiming.first_saved_frame_host_s
            timing.last_saved_frame_host_s = self.writerTiming.last_saved_frame_host_s
            timing.first_saved_frame_native_s = self.writerTiming.first_saved_frame_native_s
            timing.last_saved_frame_native_s = self.writerTiming.last_saved_frame_native_s
            timing.writer_prepare_wall_ms = self.writerTiming.writer_prepare_wall_ms
            timing.first_append_wall_ms = self.writerTiming.first_append_wall_ms
            timing.max_append_wall_ms = self.writerTiming.max_append_wall_ms
            timing.max_saved_pts_gap_ms = self.writerTiming.max_saved_pts_gap_ms
            timing.writer_not_ready_drops = self.writerTiming.writer_not_ready_drops
            if let diagnosticMovie = self.diagnosticMovie {
                guard let firstPTS = self.firstPTS, let lastPTS = self.lastPTS,
                      let end = diagnosticMovie.end(first: firstPTS, last: lastPTS, lastDuration: self.lastSampleDuration) else {
                    self.removeStaging()
                    complete(.failure(TrackError.writer("診断動画の終了位置を確定できませんでした。")))
                    return
                }
                writer.endSession(atSourceTime: end)
                timing.diagnostic_capture?.movie_session_end_native_s = end.seconds
            }
            final.capture_timing = timing
            let manifest = final
            input.markAsFinished()
            writer.finishWriting {
                do {
                    guard writer.status == .completed else { throw writer.error ?? TrackError.writer("録画を確定できません。") }
                    let json = JSONEncoder()
                    json.dateEncodingStrategy = .iso8601
                    json.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try json.encode(manifest).write(to:self.staging.appendingPathComponent("run.json"),options:.atomic)
                    try FileManager.default.moveItem(at:self.staging,to:self.destination)
                    complete(.success(self.destination))
                } catch {
                    try? FileManager.default.removeItem(at:self.staging)
                    complete(.failure(error))
                }
            }
        }
    }

    private func closePose() {
        if !closed { try? poseFile.close(); closed = true }
    }
    private func removeStaging() {
        closePose()
        if writer?.status == .writing { writer?.cancelWriting() }
        try? FileManager.default.removeItem(at:staging)
    }
    func abort() { io.async { self.removeStaging() } }
}
