import AVFoundation
import CoreGraphics

@main
struct SyncReviewSmoke {
    @MainActor static func main() async throws {
        let earlyPhone = try SyncWindow(phoneZero: -1, macDuration: 4, phoneDuration: 5)
        precondition(earlyPhone.macTrim == 0 && earlyPhone.phoneTrim == 1 && earlyPhone.duration == 4)
        let earlyMac = try SyncWindow(phoneZero: 1.5, macDuration: 5, phoneDuration: 3)
        precondition(earlyMac.macTrim == 1.5 && earlyMac.phoneTrim == 0 && earlyMac.duration == 3)
        let aligned = try SyncWindow(phoneZero: 0, macDuration: 5, phoneDuration: 3)
        precondition(aligned.macTrim == 0 && aligned.phoneTrim == 0 && aligned.duration == 3)
        do {
            _ = try SyncWindow(phoneZero: 5, macDuration: 5, phoneDuration: 3)
            preconditionFailure("Accepted disjoint ranges")
        } catch SyncReviewError.noOverlap {}
        do {
            _ = try SyncWindow(phoneZero: .nan, macDuration: 5, phoneDuration: 3)
            preconditionFailure("Accepted invalid timing")
        } catch SyncReviewError.invalidTiming {}
        print("Window tests passed")

        guard CommandLine.arguments.count > 1 else { return }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let review = try await SyncReview.load(folder)
        let item = review.playerItem()
        precondition(item.videoComposition != nil)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let clock = ContinuousClock()
        let readiness = clock.now.advanced(by: .seconds(5))
        while item.status == .unknown && clock.now < readiness {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard item.status == .readyToPlay else {
            throw ReviewStageError(stage: "再生の準備", cause: item.error ?? TestFailure.timeout)
        }
        player.play()
        let playing = clock.now.advanced(by: .seconds(5))
        while player.currentTime().seconds < 0.15 && clock.now < playing {
            try await Task.sleep(for: .milliseconds(40))
        }
        precondition(player.currentTime().seconds >= 0.15, "Player time did not advance")
        player.pause()
        let seekTime = CMTime(seconds: review.window.duration / 2, preferredTimescale: 600)
        var seekOK: Bool?
        player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero) { success in
            Task { @MainActor in seekOK = success }
        }
        let seekDeadline = clock.now.advanced(by: .seconds(5))
        while seekOK == nil && clock.now < seekDeadline { try await Task.sleep(for: .milliseconds(40)) }
        guard seekOK == true && abs(player.currentTime().seconds - seekTime.seconds) <= 0.034 else {
            throw ReviewStageError(stage: "再生位置の移動", cause: item.error ?? TestFailure.timeout)
        }
        print("Player ready, playback clock advanced, seek passed")
        let tracks = try await review.asset.loadTracks(withMediaType: .video)
        precondition(tracks.count == 2)
        for (track, trim) in zip(tracks, [review.window.macTrim, review.window.phoneTrim]) {
            let segment = try await track.load(.segments).first(where: { !$0.isEmpty })!
            precondition(abs(segment.timeMapping.source.start.seconds - trim) < 0.034)
            precondition(segment.timeMapping.target.start == .zero)
            precondition(abs(segment.timeMapping.target.duration.seconds - review.window.duration) < 0.001)
        }
        let renderer = AVAssetImageGenerator(asset: item.asset)
        renderer.videoComposition = item.videoComposition
        renderer.requestedTimeToleranceBefore = .zero
        renderer.requestedTimeToleranceAfter = .zero
        for seconds in [0.2, review.window.duration / 2, review.window.duration - 0.1] where seconds > 0 && seconds < review.window.duration {
            let result = try await renderer.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
            precondition(result.image.width == 1280 && result.image.height == 480)
            for x in [320, 960] {
                let crop = result.image.cropping(to: CGRect(x: x - 80, y: 170, width: 160, height: 140))!
                var pixel = [UInt8](repeating: 0, count: 4)
                pixel.withUnsafeMutableBytes { bytes in
                    let ctx = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                        bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                }
                precondition(pixel[..<3].contains(where: { $0 > 5 }), "Rendered side is black")
            }
        }
        print(String(format: "Rendered both views; iPhone zero %+.6f s, shared %.3f s", review.window.phoneZero, review.window.duration))
    }
}

private enum TestFailure: Error { case timeout }
