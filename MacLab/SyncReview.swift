import AVFoundation
import CoreGraphics

struct SyncWindow {
    let phoneZero: Double
    let macTrim: Double
    let phoneTrim: Double
    let duration: Double

    init(phoneZero: Double, macDuration: Double, phoneDuration: Double) throws {
        guard phoneZero.isFinite, macDuration.isFinite, phoneDuration.isFinite else {
            throw SyncReviewError.invalidTiming
        }
        self.phoneZero = phoneZero
        macTrim = max(0, phoneZero)
        phoneTrim = max(0, -phoneZero)
        duration = min(macDuration - macTrim, phoneDuration - phoneTrim)
        guard duration >= 1.0 / 30 else { throw SyncReviewError.noOverlap }
    }
}

enum SyncReviewError: LocalizedError {
    case missingFiles, invalidTiming, noOverlap, noVideo
    var errorDescription: String? {
        switch self {
        case .missingFiles: return "MacとiPhoneの動画・時刻記録が揃っているセッションを選んでください。"
        case .invalidTiming: return "録画開始の時刻記録を解釈できません。開始指示時刻での代用はしません。"
        case .noOverlap: return "両方に映っている区間がありません。"
        case .noVideo: return "動画トラックを読み込めません。"
        }
    }
}

struct ReviewStageError: LocalizedError {
    let stage: String
    let cause: Error
    var errorDescription: String? {
        let e = cause as NSError
        return "\(stage)に失敗しました（\(e.domain) \(e.code)）。"
    }
}

struct SyncReview {
    let asset: AVComposition
    let video: AVVideoComposition
    let window: SyncWindow
    let usedPostProbe: Bool
    private let scratch: ReviewScratch?

    func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = video
        return item
    }

    private struct MacTiming: Decodable { let first_saved_frame_host_s: Double }
    private struct PhoneTiming: Decodable { let capture_timing: MacTiming }
    private struct Probe: Decodable {
        let phone_minus_mac_s: Double
        let mac_probe_midpoint_host_s: Double
    }

    static func load(_ folder: URL) async throws -> SyncReview {
        func path(_ name: String) -> URL { folder.appendingPathComponent(name, isDirectory: false) }
        func read<T: Decodable>(_ name: String, _: T.Type) throws -> T {
            try JSONDecoder().decode(T.self, from: Data(contentsOf: path(name)))
        }
        let required = ["mac.mov", "iphone-video.mov", "mac-timing.json", "iphone-run.json", "sync-request.json"]
        guard required.allSatisfy({ FileManager.default.fileExists(atPath: path($0).path) })
        else { throw SyncReviewError.missingFiles }
        let a: Double, p: Double, pre: Probe, post: Probe?
        do {
            a = try read("mac-timing.json", MacTiming.self).first_saved_frame_host_s
            p = try read("iphone-run.json", PhoneTiming.self).capture_timing.first_saved_frame_host_s
            pre = try read("sync-request.json", Probe.self)
            post = FileManager.default.fileExists(atPath: path("post-sync.json").path)
                ? try read("post-sync.json", Probe.self) : nil
        } catch { throw SyncReviewError.invalidTiming }
        var offset = pre.phone_minus_mac_s
        if let post {
            let span = post.mac_probe_midpoint_host_s - pre.mac_probe_midpoint_host_s
            guard span > 0 else { throw SyncReviewError.invalidTiming }
            let f = min(1, max(0, ((p - offset) - pre.mac_probe_midpoint_host_s) / span))
            offset += f * (post.phone_minus_mac_s - offset)
        }

        let mac = path("mac.mov"), phone = path("iphone-video.mov")
        do {
            return try await compose([mac, phone], phoneZero: p - offset - a, usedPostProbe: post != nil)
        } catch let original as ReviewStageError {
            // AVFoundation can read through a separate media service. Keep a private
            // local copy for playback when the original folder cannot be opened there.
            try Task.checkCancellation()
            let scratch: ReviewScratch
            do { scratch = try ReviewScratch(copying: [mac, phone]) }
            catch { throw ReviewStageError(stage: "録画ファイルの一時読み込み", cause: error) }
            defer { withExtendedLifetime(scratch) {} }
            do {
                return try await compose(scratch.urls, phoneZero: p - offset - a,
                                         usedPostProbe: post != nil, scratch: scratch)
            } catch {
                if let fallback = error as? ReviewStageError {
                    throw ReviewStageError(stage: fallback.stage + "（一時コピーも試行済み）", cause: fallback.cause)
                }
                if error is CancellationError { throw error }
                throw original
            }
        }
    }

    private static func compose(_ urls: [URL], phoneZero: Double, usedPostProbe: Bool,
                                scratch: ReviewScratch? = nil) async throws -> SyncReview {
        let sources = urls.map { AVURLAsset(url: $0, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]) }
        let labels = ["Mac", "iPhone"]
        var tracks: [AVAssetTrack] = []
        var ranges: [CMTimeRange] = []
        for (source, label) in zip(sources, labels) {
            do {
                guard let track = try await source.loadTracks(withMediaType: .video).first
                else { throw SyncReviewError.noVideo }
                let range = try await track.load(.timeRange)
                tracks.append(track)
                ranges.append(range)
            } catch is CancellationError { throw CancellationError() }
            catch { throw ReviewStageError(stage: label + "動画の読み込み", cause: error) }
        }
        let window = try SyncWindow(phoneZero: phoneZero,
                                    macDuration: ranges[0].duration.seconds, phoneDuration: ranges[1].duration.seconds)
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600_000) }
        let trims = [time(window.macTrim), time(window.phoneTrim)]
        let duration = min(ranges[0].duration - trims[0], ranges[1].duration - trims[1])
        let composition = AVMutableComposition()
        let width: CGFloat = 640, height: CGFloat = 480
        var layers: [AVVideoCompositionLayerInstruction] = []
        for i in tracks.indices {
            guard let target = composition.addMutableTrack(withMediaType: .video,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw SyncReviewError.noVideo }
            let source = tracks[i]
            let size: CGSize
            let transform: CGAffineTransform
            do {
                try target.insertTimeRange(CMTimeRange(start: ranges[i].start + trims[i], duration: duration),
                                           of: source, at: .zero)
                size = try await source.load(.naturalSize)
                transform = try await source.load(.preferredTransform)
            } catch is CancellationError { throw CancellationError() }
            catch { throw ReviewStageError(stage: labels[i] + "動画の合成", cause: error) }
            let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
            guard bounds.width > 0, bounds.height > 0 else { throw SyncReviewError.noVideo }
            let scale = min(width / bounds.width, height / bounds.height)
            let layout = transform
                .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: CGFloat(i) * width + (width - bounds.width * scale) / 2,
                                                  y: (height - bounds.height * scale) / 2))
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: target)
            layer.setTransform(layout, at: .zero)
            layers.append(layer)
        }
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = layers
        let video = AVMutableVideoComposition()
        video.renderSize = CGSize(width: width * 2, height: height)
        video.frameDuration = CMTime(value: 1, timescale: 30)
        video.instructions = [instruction]
        return SyncReview(asset: composition, video: video, window: window, usedPostProbe: usedPostProbe, scratch: scratch)
    }
}


private final class ReviewScratch {
    let folder: URL
    let urls: [URL]

    init(copying sources: [URL]) throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("PoseLabReview-" + UUID().uuidString, isDirectory: true)
        let copies = sources.map { directory.appendingPathComponent($0.lastPathComponent) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for (source, copy) in zip(sources, copies) {
                try fm.copyItem(at: source, to: copy)
            }
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
        folder = directory
        urls = copies
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}
