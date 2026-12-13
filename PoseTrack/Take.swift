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
    var evidence_storage_failure: EvidenceRecordingPolicy.StorageFailure?
    var evidence_video_bytes: Int64?
    var evidence_video_fragments: Int?
    var evidence_interrupted: Bool?
}


final class Take {
    // Mutated only on Pipeline's capture queue, then copied when finishing.
    var info: RunInfo
    private var captureTiming: CaptureTiming
    let diagnosticMovie: DiagnosticMovieLimit?
    private let evidenceRecording: Bool
    private let evidenceVideoLimit: Int64
    private var evidenceMovie: EvidenceMovieSink?
    private var evidenceFailure: EvidenceRecordingPolicy.StorageFailure?
    private var evidenceFrames = EvidenceRecordingPolicy.FrameBudget()
    private var evidencePoseBytes: Int64 = 0
    private var lastStorageCheck = -Double.infinity
    var onEvidenceStorageFailure: (() -> Void)?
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
         diagnosticMovie: DiagnosticMovieLimit? = nil, evidenceRecording: Bool = false,
         evidenceVideoLimit: Int64 = EvidenceRecordingPolicy.videoBytes, writerQueue: DispatchQueue = DispatchQueue(label:"posetrack.writer",qos:.userInitiated)) throws {
        io = writerQueue
        self.diagnosticMovie = diagnosticMovie
        self.evidenceRecording = evidenceRecording
        self.evidenceVideoLimit = evidenceVideoLimit
        guard (diagnosticMovie == nil || diagnosticMovie?.window.start_host_s == plannedStart),
              !evidenceRecording || diagnosticMovie != nil else { throw TrackError.badCapture }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        if evidenceRecording { try EvidenceRecordingPolicy.requireSpace(at: root, bytes: EvidenceRecordingPolicy.sourcePreflightBytes) }
        let now = Date()
        let date = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let name = date + "_" + UUID().uuidString
        let temp = root.appendingPathComponent("." + name, isDirectory: true)
        let final = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        let file = temp.appendingPathComponent("landmarks.ndjson")
        do {
            try Data().write(to: file)
            if evidenceRecording { try Data().write(to: temp.appendingPathComponent("evidence-incomplete"), options: .withoutOverwriting) }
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
        if evidenceRecording, Int64(width) * Int64(height) > EvidenceRecordingPolicy.maxPixels { throw TrackError.badCapture }
        let url = staging.appendingPathComponent("video.mov")
        let w: AVAssetWriter
        if evidenceRecording {
            let bounded = try EvidenceMovieSink(url: url, limit: evidenceVideoLimit)
            evidenceMovie = bounded
            w = bounded.writer
        } else {
            w = try AVAssetWriter(outputURL: url, fileType: .mov)
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ]
        if evidenceRecording { settings[AVVideoCompressionPropertiesKey] = EvidenceRecordingPolicy.videoCompressionSettings() }
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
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
            if self.evidenceRecording {
                guard self.checkEvidenceStorage(),
                      let hostPTS, self.evidenceFrames.admit(at: hostPTS) else { return }
            }
            do { try self.appendVideo(sample,ticket:ticket,pts:pts,width:width,height:height,hostPTS:hostPTS) }
            catch {
                self.failure = error
                self.rejectedFrames += 1
                if self.evidenceRecording { self.stopForEvidenceStorage(.writerFailed) }
            }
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
        let toEncode: CMSampleBuffer
        if let evidenceMovie, let diagnosticMovie {
            guard let clipped = evidenceMovie.sampleInsideWindow(sample, first: firstPTS ?? pts, window: diagnosticMovie)
            else { throw TrackError.badCapture }
            toEncode = clipped
            if firstPTS == nil { evidenceMovie.start(at: pts, window: diagnosticMovie) }
        } else {
            toEncode = sample
            if firstPTS == nil { writer.startSession(atSourceTime: pts) }
        }
        let now = LabClock.now
        guard input.append(toEncode) else { throw writer.error ?? TrackError.writer("フレームを保存できません。") }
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
        if diagnosticMovie != nil { lastSampleDuration = toEncode.duration }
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
                if self.evidenceRecording {
                    guard self.checkEvidenceStorage() else { return }
                    guard Int64(data.count) <= EvidenceRecordingPolicy.observationsBytes - self.evidencePoseBytes else {
                        self.stopForEvidenceStorage(.observationBudget)
                        return
                    }
                }
                try self.poseFile.write(contentsOf:data)
                self.evidencePoseBytes += Int64(data.count)
                self.poseRows += 1
                if !joints.isEmpty { self.poseDetected += 1 }
            } catch {
                if self.evidenceRecording { self.stopForEvidenceStorage(.writerFailed) }
                else { self.failure = error }
            }
        }
    }

    func pollEvidenceStorage() {
        io.async { _ = self.checkEvidenceStorage() }
    }

    private func stopForEvidenceStorage(_ reason: EvidenceRecordingPolicy.StorageFailure) {
        guard evidenceFailure == nil else { return }
        evidenceFailure = reason
        onEvidenceStorageFailure?()
    }

    private func checkEvidenceStorage() -> Bool {
        guard evidenceRecording, !closed else { return !closed }
        if let reason = evidenceMovie?.status.failure { stopForEvidenceStorage(reason) }
        guard evidenceFailure == nil else { return false }
        let now = LabClock.now
        if now - lastStorageCheck >= 1 {
            lastStorageCheck = now
            do {
                try EvidenceRecordingPolicy.requireSpace(at: staging, bytes: EvidenceRecordingPolicy.freeFloor)
            } catch let reason as EvidenceRecordingPolicy.StorageFailure { stopForEvidenceStorage(reason) }
            catch { stopForEvidenceStorage(.writerFailed) }
        }
        return evidenceFailure == nil
    }

    private func preserveOrDiscardFailure() {
        if evidenceRecording {
            if writer?.status == .writing { writer?.cancelWriting() }
            evidenceMovie?.close()
            // The marker created before recording remains even if the volume is now full.
            try? FileManager.default.moveItem(at: staging, to: destination)
        } else { removeStaging() }
    }

    func finish(reason: CaptureObservationTap.EndReason = .requested,
                _ complete: @escaping (Result<URL, Error>) -> Void) {
        let base = info
        let baseTiming = captureTiming
        io.async {
            self.closePose()
            if let failure = self.failure { self.preserveOrDiscardFailure(); complete(.failure(failure)); return }
            guard let writer = self.writer, let input = self.input, self.acceptedFrames > 0 else {
                self.preserveOrDiscardFailure()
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
                    self.preserveOrDiscardFailure()
                    complete(.failure(TrackError.writer("診断動画の終了位置を確定できませんでした。")))
                    return
                }
                writer.endSession(atSourceTime: end)
                timing.diagnostic_capture?.movie_session_end_native_s = end.seconds
            }
            timing.evidence_storage_failure = self.evidenceFailure
            if self.evidenceRecording, reason == .interrupted || reason == .suspended {
                timing.evidence_interrupted = true
            }
            final.capture_timing = timing
            input.markAsFinished()
            writer.finishWriting {
                do {
                    guard writer.status == .completed else { throw writer.error ?? TrackError.writer("録画を確定できません。") }
                    var manifest = final
                    if let output = self.evidenceMovie?.close() {
                        manifest.capture_timing?.evidence_video_bytes = output.bytes
                        manifest.capture_timing?.evidence_video_fragments = output.fragments
                        if let reason = output.failure { manifest.capture_timing?.evidence_storage_failure = reason }
                        else if output.fragments == 0 { manifest.capture_timing?.evidence_storage_failure = .writerFailed }
                    }
                    let json = JSONEncoder()
                    json.dateEncodingStrategy = .iso8601
                    json.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let bytes = try json.encode(manifest)
                    if self.evidenceRecording && bytes.count > EvidenceRecordingPolicy.manifestBytes {
                        throw EvidenceRecordingPolicy.StorageFailure.manifestBudget
                    }
                    try bytes.write(to:self.staging.appendingPathComponent("run.json"),options:.atomic)
                    try FileManager.default.moveItem(at:self.staging,to:self.destination)
                    if self.evidenceRecording, manifest.capture_timing?.evidence_storage_failure == nil,
                       manifest.capture_timing?.evidence_interrupted != true {
                        try? FileManager.default.removeItem(at: self.destination.appendingPathComponent("evidence-incomplete"))
                    }
                    complete(.success(self.destination))
                } catch {
                    self.preserveOrDiscardFailure()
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
        evidenceMovie?.close()
        try? FileManager.default.removeItem(at:staging)
    }
    func abort() { io.async { self.removeStaging() } }
}
