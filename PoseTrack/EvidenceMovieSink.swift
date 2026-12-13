import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// The verification encoder produces segments in memory. It never opens an
/// output URL. This is the sole writer of the on-disk video, including flush.
final class EvidenceMovieSink: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    struct Status {
        fileprivate(set) var bytes: Int64 = 0
        fileprivate(set) var fragments = 0
        fileprivate(set) var failure: EvidenceRecordingPolicy.StorageFailure?
    }

    let writer: AVAssetWriter
    private let file: FileHandle
    private let directory: URL
    private let limit: Int64
    private let lock = NSLock()
    private var current = Status()
    private var initialized = false
    private var closed = false
    private var origin: CMTime?
    private var endOffset: CMTime?

    var status: Status { lock.withLock { current } }

    init(url: URL, limit: Int64) throws {
        guard (1...EvidenceRecordingPolicy.videoBytes).contains(limit) else {
            throw EvidenceRecordingPolicy.StorageFailure.videoBudget
        }
        self.limit = limit
        directory = url.deletingLastPathComponent()
        try Data().write(to: url, options: .withoutOverwriting)
        do { file = try FileHandle(forWritingTo: url) }
        catch { try? FileManager.default.removeItem(at: url); throw error }

        writer = AVAssetWriter(contentType: .mpeg4Movie)
        super.init()
        writer.delegate = self
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.initialSegmentStartTime = .zero
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
    }

    func start(at first: CMTime, window: DiagnosticMovieLimit) {
        let length = CMTime(seconds: window.window.end_host_s_exclusive - window.window.start_host_s,
                            preferredTimescale: DiagnosticMovieLimit.timescale)
        let room = min(length, CMTimeSubtract(window.nativeDeadline, first))
        lock.withLock {
            origin = first
            endOffset = CMTimeConvertScale(room, timescale: DiagnosticMovieLimit.timescale, method: .roundTowardZero)
        }
        writer.startSession(atSourceTime: first)
    }

    /// Fragmented output may use the final sample duration instead of the
    /// session edit. Supply the shortened duration to the encoder itself.
    func sampleInsideWindow(_ sample: CMSampleBuffer, first: CMTime, window: DiagnosticMovieLimit) -> CMSampleBuffer? {
        let pts = sample.presentationTimeStamp
        guard sample.numSamples == 1, let end = window.end(first: first, last: pts, lastDuration: sample.duration) else { return nil }
        let duration = CMTimeConvertScale(end - pts, timescale: DiagnosticMovieLimit.timescale, method: .roundTowardZero)
        guard duration > .zero else { return nil }
        if sample.duration == duration { return sample }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: sample.decodeTimeStamp)
        var clipped: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
                                                    sampleTimingArray: &timing, sampleBufferOut: &clipped) == noErr else { return nil }
        return clipped
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData bytes: Data, segmentType: AVAssetSegmentType,
                     segmentReport: AVAssetSegmentReport?) {
        lock.withLock {
            guard !closed, current.failure == nil else { return }
            let count = Int64(bytes.count)
            guard count > 0, count <= limit - current.bytes else {
                current.failure = .videoBudget
                return
            }
            switch segmentType {
            case .initialization:
                guard !initialized else { current.failure = .writerFailed; return }
            case .separable:
                // The delegate reports native presentation time. The file's
                // presentation starts at zero relative to the first native PTS.
                guard initialized, let origin, let endOffset,
                      let tracks = segmentReport?.trackReports, tracks.count == 1,
                      let track = tracks.first, track.mediaType == .video,
                      track.earliestPresentationTimeStamp.isNumeric, track.earliestPresentationTimeStamp >= origin,
                      track.duration.isNumeric, track.duration > .zero,
                      (track.earliestPresentationTimeStamp - origin) + track.duration <= endOffset else {
                    current.failure = .writerFailed
                    return
                }
            @unknown default:
                current.failure = .writerFailed
                return
            }
            do {
                try EvidenceRecordingPolicy.requireSpace(at: directory, bytes: EvidenceRecordingPolicy.freeFloor + count)
                try file.write(contentsOf: bytes)
            } catch {
                // A short system write could leave part of this fragment at
                // the tail. It was still bounded by the pre-write byte check.
                try? file.truncate(atOffset: UInt64(current.bytes))
                current.failure = (error as? EvidenceRecordingPolicy.StorageFailure) ?? .writerFailed
                return
            }
            current.bytes += count
            if segmentType == .initialization { initialized = true }
            else { current.fragments += 1 }
        }
    }

    @discardableResult
    func close() -> Status {
        lock.withLock {
            if !closed {
                closed = true
                do { try file.close() }
                catch { if current.failure == nil { current.failure = .writerFailed } }
            }
            return current
        }
    }

    deinit { close() }
}
