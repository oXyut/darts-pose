import AVKit
import Combine
import SwiftUI

struct SyncReviewSheet: View {
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var review: SyncReview?
    @State private var player: AVPlayer?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("同期再生").font(.title2.bold())
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error {
                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
            } else if let review, let player {
                HStack {
                    Text("Mac").frame(maxWidth: .infinity)
                    Text("iPhone").frame(maxWidth: .infinity)
                }.font(.headline)
                SyncReviewPlayer(player: player).frame(minHeight: 340)
                let w = review.window
                let lead = w.phoneZero < 0 ? "iPhone" : "Mac"
                let trim = max(w.macTrim, w.phoneTrim)
                Text(trim >= 0.001
                     ? String(format: "%@の冒頭 %.3f 秒を除き、共通区間 %.2f 秒を再生", lead, trim, w.duration)
                     : String(format: "共通区間 %.2f 秒を再生", w.duration))
                Text(review.usedPostProbe ? "録画前後の時計差で補正。元動画は変更しません。"
                                        : "録画前の時計差で補正。元動画は変更しません。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ProgressView("録画時刻を照合中")
            }
        }
        .padding(20).frame(width: 940).frame(minHeight: 150)
        .task {
            do {
                let data = try await SyncReview.load(folder)
                try Task.checkCancellation()
                review = data
                let item = data.playerItem()
                player = AVPlayer(playerItem: item)
            } catch is CancellationError {} catch {
                self.error = error.localizedDescription
            }
        }
        .onReceive(player?.currentItem?.publisher(for: \.status).eraseToAnyPublisher()
                   ?? Empty<AVPlayerItem.Status, Never>().eraseToAnyPublisher()) { status in
            guard status == .failed, let cause = player?.currentItem?.error else { return }
            player?.pause()
            error = ReviewStageError(stage: "同期動画の再生", cause: cause).localizedDescription
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }
    }
}

private struct SyncReviewPlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
