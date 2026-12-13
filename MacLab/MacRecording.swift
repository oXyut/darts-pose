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
    }
    enum Failure: Error { case invalidPreparation, writerFailed }
    let url: URL
    let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let clock: () -> Double
    private(set) var evidence: Evidence
    private var committed = false
    private var sessionStarted = false
    private(set) var stopping = false

    init(url: URL, format: CMFormatDescription, requestedStart: Double, prepareRequested: Double,
         cameraRunning: Double? = nil, cameraReadyFrame: Double? = nil, diagnosticWindow: DiagnosticCaptureWindow? = nil,
         now: @escaping () -> Double) throws {
        guard requestedStart.isFinite, prepareRequested.isFinite,
              diagnosticWindow == nil || diagnosticWindow?.start_host_s == requestedStart,
              !FileManager.default.fileExists(atPath: url.path) else { throw Failure.invalidPreparation }
        self.url = url; self.clock = now
        evidence = Evidence(requested_start_host_s: requestedStart, prepare_requested_host_s: prepareRequested)
        evidence.diagnostic_capture = diagnosticWindow.map { DiagnosticCaptureTiming(window: $0) }
        evidence.camera_running_return_host_s = cameraRunning
        evidence.camera_ready_frame_host_s = cameraReadyFrame
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width > 0, dimensions.height > 0 else { throw Failure.invalidPreparation }
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(dimensions.width), AVVideoHeightKey: Int(dimensions.height)
        ], sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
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
        guard input.isReadyForMoreMediaData else { evidence.writer_not_ready_frames += 1; return false }
        if !sessionStarted {
            // Native capture PTS establishes the file origin; the requested time is never substituted.
            writer.startSession(atSourceTime: sample.presentationTimeStamp); sessionStarted = true
        }
        guard input.append(sample) else { return false }
        if evidence.first_saved_frame_host_s == nil {
            evidence.first_saved_frame_host_s = host
            evidence.first_saved_frame_native_s = sample.presentationTimeStamp.seconds
            evidence.first_saved_frame_callback_host_s = callback
            evidence.first_append_completed_host_s = clock()
        }
        evidence.last_saved_frame_host_s = host; evidence.saved_frames += 1
        return true
    }
    func stop(now: Double, executed: Double? = nil, completed: @escaping () -> Void) {
        guard !stopping else { return }
        stopping = true; evidence.stop_requested_host_s = now; evidence.stop_executed_host_s = executed ?? now
        guard evidence.saved_frames > 0, writer.status == .writing else {
            if writer.status == .writing { writer.cancelWriting() }; completed(); return
        }
        input.markAsFinished(); writer.finishWriting(completionHandler: completed)
    }
    func persistEvidence(finishedAt: Double) throws {
        evidence.finish_callback_host_s = finishedAt
        let data = try JSONEncoder().encode(evidence)
        try data.write(to: url.deletingLastPathComponent().appendingPathComponent("mac-timing.json"), options: .atomic)
    }
    func cancelPreparation() {
        guard evidence.saved_frames == 0 else { return }
        stopping = true; writer.cancelWriting()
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
