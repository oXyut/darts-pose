import AVFoundation
import SwiftUI
import UIKit

@main
struct PoseTrackApp: App {
    var body: some Scene { WindowGroup { Studio() } }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.preview.videoGravity = .resizeAspect
        v.preview.session = session
        return v
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if let c = view.preview.connection {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = false
            }
        }
    }
}

struct Skeleton: View {
    let joints: [Joint]
    let frame: CGSize
    private let links: [(Int, Int)] = [
        (11,12),(11,13),(13,15),(12,14),(14,16),(15,17),(15,19),(15,21),(16,18),(16,20),(16,22),
        (11,23),(12,24),(23,24),(23,25),(25,27),(24,26),(26,28),(27,29),(29,31),(28,30),(30,32)
    ]

    var body: some View {
        Canvas { ctx, size in
            let scale = min(size.width / frame.width, size.height / frame.height)
            let w = frame.width * scale, h = frame.height * scale
            let x = (size.width - w) / 2, y = (size.height - h) / 2
            let shown = joints.filter {
                ($0.visibility ?? 1) >= 0.5 && ($0.presence ?? 1) >= 0.5 &&
                (0...1).contains($0.x) && (0...1).contains($0.y)
            }
            let map = Dictionary(uniqueKeysWithValues: shown.map {
                ($0.i, CGPoint(x: x + CGFloat($0.x) * w, y: y + CGFloat($0.y) * h))
            })
            var path = Path()
            for (a, b) in links {
                guard let p = map[a], let q = map[b] else { continue }
                path.move(to: p); path.addLine(to: q)
            }
            ctx.stroke(path, with: .color(.mint), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            for p in map.values {
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)), with: .color(.white))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct Studio: View {
    @StateObject private var tracker = Pipeline()
    @Environment(\.scenePhase) private var phase
    @State private var showRuns = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("PoseTrack").font(.title2.bold())
                    Text("BLAZEPOSE · DEVICE LAB").font(.caption2.monospaced()).foregroundStyle(.mint)
                }
                Spacer()
                Button { showRuns = true } label: {
                    Label("記録", systemImage: "folder").font(.subheadline)
                }.accessibilityIdentifier("runs")
            }

            ZStack {
                Color.black
                Preview(session: tracker.session)
                Skeleton(joints: tracker.joints, frame: tracker.frameSize)
                if !tracker.ready {
                    Button("カメラを開始") { tracker.start() }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("startCamera")
                }
                if tracker.recording {
                    Label("REC", systemImage: "circle.fill")
                        .font(.caption.monospaced().bold()).foregroundStyle(.red)
                        .padding(8).background(.black.opacity(0.7), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(10)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Text(tracker.ready ? (tracker.joints.isEmpty ? "姿勢を探索中" : "追跡中") : "カメラ停止中")
                .font(.footnote).foregroundStyle(.secondary)

            HStack(spacing: 6) {
                metric("入力 FPS", tracker.stats.camera.formatted(.number.precision(.fractionLength(1))))
                metric("推論 FPS", tracker.stats.pose.formatted(.number.precision(.fractionLength(1))))
                metric("最新 ms", tracker.stats.latency.formatted(.number.precision(.fractionLength(1))))
                metric("入力落ち", "\(tracker.stats.drops)")
            }.accessibilityIdentifier("metrics")

            Picker("推論上限", selection: Binding(get: { tracker.targetFPS }, set: { tracker.setRate($0) })) {
                ForEach([10, 20, 30], id: \.self) { Text("\($0) FPS").tag($0) }
            }.pickerStyle(.segmented).disabled(tracker.recording || tracker.saving)

            Button {
                if tracker.recording { tracker.endRecording() } else { tracker.beginRecording() }
            } label: {
                Label(tracker.saving ? "保存中…" : tracker.recording ? "録画を停止" : "録画を開始",
                      systemImage: tracker.recording ? "stop.circle.fill" : "record.circle")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }.buttonStyle(.borderedProminent)
                .tint(tracker.recording ? .red : .mint)
                .disabled(!tracker.ready || tracker.saving)
                .accessibilityIdentifier("record")
        }
        .padding()
        .preferredColorScheme(.dark)
        .onChange(of: phase) { _, next in
            if next == .background { tracker.suspend() }
        }
        .sheet(isPresented: $showRuns) { runs }
        .alert("PoseTrack", isPresented: Binding(get: { tracker.error != nil }, set: { if !$0 { tracker.error = nil } })) {
            Button("閉じる", role: .cancel) { tracker.error = nil }
        } message: { Text(tracker.error ?? "") }
        .statusBarHidden(false)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit().bold())
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(7).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var runs: some View {
        NavigationStack {
            List {
                if tracker.runs.isEmpty { Text("まだ記録はありません。") }
                ForEach(tracker.runs, id: \.self) { run in
                    Section(String(run.lastPathComponent.prefix(20))) {
                        ShareLink(item: run.appendingPathComponent("video.mov")) { Label("動画", systemImage: "film") }
                        ShareLink(item: run.appendingPathComponent("landmarks.ndjson")) { Label("関節座標", systemImage: "point.3.connected.trianglepath.dotted") }
                        ShareLink(item: run.appendingPathComponent("run.json")) { Label("計測情報", systemImage: "list.bullet.rectangle") }
                    }
                }
            }.navigationTitle("記録")
                .toolbar { Button("閉じる") { showRuns = false } }
        }
    }
}
