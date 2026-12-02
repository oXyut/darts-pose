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

struct SyncReview {
    let asset: AVComposition
    let video: AVVideoComposition
    let window: SyncWindow
    let usedPostProbe: Bool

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

        let sources = [AVURLAsset(url: path("mac.mov")), AVURLAsset(url: path("iphone-video.mov"))]
        var tracks: [AVAssetTrack] = []
        var ranges: [CMTimeRange] = []
        for source in sources {
            guard let track = try await source.loadTracks(withMediaType: .video).first
            else { throw SyncReviewError.noVideo }
            tracks.append(track)
            ranges.append(try await track.load(.timeRange))
        }
        let window = try SyncWindow(phoneZero: p - offset - a,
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
            try target.insertTimeRange(CMTimeRange(start: ranges[i].start + trims[i], duration: duration),
                                       of: source, at: .zero)
            let size = try await source.load(.naturalSize)
            let transform = try await source.load(.preferredTransform)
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
        return SyncReview(asset: composition, video: video, window: window, usedPostProbe: post != nil)
    }
}
