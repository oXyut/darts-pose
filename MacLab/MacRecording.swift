import AVFoundation
import Foundation

/// Queue-confined writer. Preparing never accepts a frame; commit and the
/// measured source-host threshold must both be satisfied before the first append.
final class MacRecording {
    struct Evidence: Codable {
        let schema_version = 2
        let requested_start_host_s: Double
        let prepare_requested_host_s: Double
        var writer_ready_host_s: Double?
        var start_requested_host_s: Double?
        var start_command_host_s: Double?
        var camera_running_return_host_s: Double?
        var camera_ready_frame_host_s: Double?
        var first_camera_callback_host_s: Double?
        var first_saved_frame_host_s: Double?
        var first_saved_frame_native_s: Double?
        var first_saved_frame_callback_host_s: Double?
        var first_append_completed_host_s: Double?
        var last_saved_frame_host_s: Double?
        var stop_requested_host_s: Double?
        var stop_executed_host_s: Double?
        var finish_callback_host_s: Double?
        var saved_frames = 0
        var writer_not_ready_frames = 0
        var diagnostic_capture: DiagnosticCaptureTiming?
        var evidence_storage_failure: EvidenceRecordingPolicy.StorageFailure?
        var evidence_video_bytes: Int64?
        var evidence_video_fragments: Int?
    }
    enum Failure: Error { case invalidPreparation, writerFailed }
    let url: URL
    let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let clock: () -> Double
    let boundedMovie: DiagnosticMovieLimit?
    private let evidenceMovie: EvidenceMovieSink?
    var hasSavedEvidenceVideo: Bool { evidenceMovie.map { $0.status.fragments > 0 } ?? true }
    private var frames = EvidenceRecordingPolicy.FrameBudget()
    private var lastStorageCheck = -Double.infinity
    private(set) var evidence: Evidence
    private var committed = false
    private var sessionStarted = false
    private var firstPTS: CMTime?
    private var lastPTS: CMTime?
    private var lastDuration = CMTime.invalid
    private(set) var stopping = false

    init(url: URL, format: CMFormatDescription, requestedStart: Double, prepareRequested: Double,
         cameraRunning: Double? = nil, cameraReadyFrame: Double? = nil, diagnosticMovie: DiagnosticMovieLimit? = nil,
         evidenceRecording: Bool = false, evidenceVideoLimit: Int64 = EvidenceRecordingPolicy.videoBytes,
         now: @escaping () -> Double) throws {
        guard requestedStart.isFinite, prepareRequested.isFinite,
              diagnosticMovie == nil || diagnosticMovie?.window.start_host_s == requestedStart,
              !evidenceRecording || diagnosticMovie != nil,
              !FileManager.default.fileExists(atPath: url.path) else { throw Failure.invalidPreparation }
        self.url = url; self.clock = now; self.boundedMovie = diagnosticMovie
        evidence = Evidence(requested_start_host_s: requestedStart, prepare_requested_host_s: prepareRequested)
        if evidenceRecording { try EvidenceRecordingPolicy.requireSpace(at: url.deletingLastPathComponent(), bytes: EvidenceRecordingPolicy.macPreflightBytes) }
        evidence.diagnostic_capture = diagnosticMovie.map { DiagnosticCaptureTiming(window: $0.window) }
        evidence.camera_running_return_host_s = cameraRunning
        evidence.camera_ready_frame_host_s = cameraReadyFrame
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width > 0, dimensions.height > 0 else { throw Failure.invalidPreparation }
        if evidenceRecording,
           Int64(dimensions.width) * Int64(dimensions.height) > EvidenceRecordingPolicy.maxPixels {
            throw Failure.invalidPreparation
        }
        if evidenceRecording {
            let bounded = try EvidenceMovieSink(url: url, limit: evidenceVideoLimit)
            evidenceMovie = bounded
            writer = bounded.writer
        } else {
            evidenceMovie = nil
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(dimensions.width), AVVideoHeightKey: Int(dimensions.height)
        ]
        if evidenceRecording { settings[AVVideoCompressionPropertiesKey] = EvidenceRecordingPolicy.videoCompressionSettings() }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        if diagnosticMovie != nil {
            writer.movieTimeScale = DiagnosticMovieLimit.timescale
            input.mediaTimeScale = DiagnosticMovieLimit.timescale
        }
        guard writer.canAdd(input) else { throw Failure.invalidPreparation }
        writer.add(input)
        guard writer.startWriting() else { throw Failure.writerFailed }
        evidence.writer_ready_host_s = now()
    }
    func commit(now: Double, requested: Double? = nil) {
        guard !stopping, !committed, now.isFinite else { return }
        committed = true; evidence.start_requested_host_s = requested ?? now; evidence.start_command_host_s = now
    }
    @discardableResult
    func append(_ sample: CMSampleBuffer, host: Double?, callback: Double) -> Bool {
        guard !stopping, callback.isFinite else { return false }
        if committed, let position = evidence.diagnostic_capture?.classify(host), position != .inside { return false }
        guard let host, host.isFinite else { return false }
        if evidence.first_camera_callback_host_s == nil { evidence.first_camera_callback_host_s = callback }
        guard committed, host >= evidence.requested_start_host_s,
              sample.presentationTimeStamp.isNumeric, writer.status == .writing else { return false }
        let pts = sample.presentationTimeStamp
        if let boundedMovie,
           !boundedMovie.admits(pts) || lastPTS.map({ pts <= $0 }) == true { return false }
        guard input.isReadyForMoreMediaData else { evidence.writer_not_ready_frames += 1; return false }
        let toEncode: CMSampleBuffer
        if let evidenceMovie, let boundedMovie {
            guard checkEvidenceStorage(at: callback), frames.admit(at: host),
                  let clipped = evidenceMovie.sampleInsideWindow(sample, first: firstPTS ?? pts, window: boundedMovie)
            else { return false }
            toEncode = clipped
        } else { toEncode = sample }
        if !sessionStarted {
            // Native capture PTS establishes the file origin; the requested time is never substituted.
            if let evidenceMovie, let boundedMovie { evidenceMovie.start(at: pts, window: boundedMovie) }
            else { writer.startSession(atSourceTime: pts) }
            sessionStarted = true
        }
        guard input.append(toEncode) else {
            // A diagnostic session may not start with an empty edit.
            if evidenceMovie != nil { evidence.evidence_storage_failure = .writerFailed }
            if boundedMovie != nil, firstPTS == nil, writer.status == .writing { writer.cancelWriting() }
            return false
        }
        if evidence.first_saved_frame_host_s == nil {
            evidence.first_saved_frame_host_s = host
            evidence.first_saved_frame_native_s = sample.presentationTimeStamp.seconds
            evidence.first_saved_frame_callback_host_s = callback
            evidence.first_append_completed_host_s = clock()
        }
        evidence.last_saved_frame_host_s = host; evidence.saved_frames += 1
        if boundedMovie != nil {
            if firstPTS == nil { firstPTS = pts }
            lastPTS = pts
            lastDuration = toEncode.duration
        }
        return true
    }
    func stop(now: Double, executed: Double? = nil, completed: @escaping () -> Void) {
        guard !stopping else { return }
        stopping = true; evidence.stop_requested_host_s = now; evidence.stop_executed_host_s = executed ?? now
        guard evidence.saved_frames > 0, writer.status == .writing else {
            if writer.status == .writing { writer.cancelWriting() }; completed(); return
        }
        if let boundedMovie {
            guard let firstPTS, let lastPTS,
                  let end = boundedMovie.end(first: firstPTS, last: lastPTS, lastDuration: lastDuration) else {
                writer.cancelWriting(); completed(); return
            }
            writer.endSession(atSourceTime: end)
            evidence.diagnostic_capture?.movie_session_end_native_s = end.seconds
        }
        input.markAsFinished(); writer.finishWriting(completionHandler: completed)
    }
    func checkEvidenceStorage(at now: Double) -> Bool {
        guard let evidenceMovie else { return true }
        if let reason = evidenceMovie.status.failure { evidence.evidence_storage_failure = reason }
        guard evidence.evidence_storage_failure == nil else { return false }
        if now - lastStorageCheck >= 1 {
            lastStorageCheck = now
            do {
                try EvidenceRecordingPolicy.requireSpace(at: url.deletingLastPathComponent(),
                                                         bytes: EvidenceRecordingPolicy.freeFloor)
            } catch let reason as EvidenceRecordingPolicy.StorageFailure { evidence.evidence_storage_failure = reason }
            catch { evidence.evidence_storage_failure = .writerFailed }
        }
        return evidence.evidence_storage_failure == nil
    }

    func persistEvidence(finishedAt: Double) throws {
        if let output = evidenceMovie?.close() {
            evidence.evidence_video_bytes = output.bytes
            evidence.evidence_video_fragments = output.fragments
            if let reason = output.failure { evidence.evidence_storage_failure = reason }
            else if output.fragments == 0 { evidence.evidence_storage_failure = .writerFailed }
        }
        evidence.finish_callback_host_s = finishedAt
        let data = try JSONEncoder().encode(evidence)
        if evidenceMovie != nil {
            guard data.count <= EvidenceRecordingPolicy.manifestBytes else { throw EvidenceRecordingPolicy.StorageFailure.manifestBudget }
            try EvidenceRecordingPolicy.requireSpace(at: url.deletingLastPathComponent(), bytes: Int64(data.count))
        }
        try data.write(to: url.deletingLastPathComponent().appendingPathComponent("mac-timing.json"), options: .atomic)
    }
    func cancelPreparation() {
        guard evidence.saved_frames == 0 else { return }
        stopping = true; writer.cancelWriting()
        evidenceMovie?.close()
        try? FileManager.default.removeItem(at: url)
    }
}

/// Start alignment and saved duration answer separate questions. Callers must
/// supply their acceptance windows; neither a timer nor a requested start is evidence.
struct CaptureTimingAssessment {
    let requestedStart: Double
    let firstSavedFrame: Double?
    let savedDuration: Double?
    var startDelta: Double? {
        guard requestedStart.isFinite, let firstSavedFrame, firstSavedFrame.isFinite else { return nil }
        return firstSavedFrame - requestedStart
    }
    func startWithin(_ tolerance: Double) -> Bool {
        guard tolerance.isFinite, tolerance >= 0, let startDelta else { return false }
        return abs(startDelta) <= tolerance
    }
    func durationWithin(_ window: ClosedRange<Double>) -> Bool {
        guard let savedDuration, savedDuration.isFinite else { return false }
        return window.contains(savedDuration)
    }
}
