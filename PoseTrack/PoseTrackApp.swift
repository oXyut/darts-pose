import AVFoundation
import SwiftUI
import UIKit

@main
struct PoseTrackApp: App {
    var body: some Scene { WindowGroup { Studio() } }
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

// Observe this app window's orientation, not the device's gravity or a global scene.
private struct CaptureWindowOrientationReader: UIViewRepresentable {
    let changed: (UIInterfaceOrientation) -> Void

    func makeUIView(context: Context) -> Observer { Observer() }
    func updateUIView(_ view: Observer, context: Context) { view.changed=changed; view.read() }
    static func dismantleUIView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: UIView {
        var changed: ((UIInterfaceOrientation) -> Void)?
        private var timer: Timer?
        private var previous: UIInterfaceOrientation = .unknown

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop(); previous = .unknown
            guard window != nil else { return }
            read()
            // A 180° rotation or windowing change need not change the view's bounds.
            let t=Timer(timeInterval:0.25,repeats:true) { [weak self] _ in
                MainActor.assumeIsolated { self?.read() }
            }
            RunLoop.main.add(t,forMode:.common)
            timer=t
        }

        override func layoutSubviews() { super.layoutSubviews(); read() }
        func stop() { timer?.invalidate();timer=nil }
        func read() {
            guard let scene=window?.windowScene else { return }
            let current: UIInterfaceOrientation
            if #available(iOS 26.0,*) { current=scene.effectiveGeometry.interfaceOrientation }
            else { current=scene.interfaceOrientation }
            guard current != .unknown,current != previous,let changed else { return }
            previous=current
            changed(current)
        }
    }
}

struct Studio: View {
    @StateObject private var tracker = Pipeline()
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showRuns = false
    @State private var pendingRunDeletion: URL?
    @State private var showRunDeletion = false
    @State private var showDiagnostics = false
    @StateObject private var diagnostics = CaptureDiagnosticsModel()
    @State private var showLab = false
    @StateObject private var lab = PhoneLab()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(LabBuildScope.countUpVerification ? "PoseTrack · 1ゲーム照合" : LabBuildScope.diagnostics ? "PoseTrack Diagnostics" : "PoseTrack").font(.title2.bold())
#if !POSE_COUNTUP_VERIFICATION
                    Text("BLAZEPOSE · DEVICE LAB").font(.caption2.monospaced()).foregroundStyle(.mint)
#endif
                }
                Spacer()
                Button("Mac連携") { lab.pipeline = tracker; showLab = true }.font(.caption)
#if !POSE_COUNTUP_VERIFICATION
                Button { showDiagnostics = true } label: {
                    Image(systemName: "waveform.path").accessibilityLabel("ローカル観測ログ")
                }.accessibilityIdentifier("localDiagnostics")
                Button { showRuns = true } label: {
                    Label("記録", systemImage: "folder").font(.subheadline)
                }.accessibilityIdentifier("runs")
#endif
            }

            if let warning = diagnostics.warning {
                Text(warning).font(.footnote).foregroundStyle(.orange)
            }

            if verticalSizeClass == .compact && UIDevice.current.userInterfaceIdiom == .phone {
                HStack(alignment: .top, spacing: 12) {
                    cameraPreview.frame(maxWidth: .infinity)
                    ScrollView { captureControls }
                        .frame(width: 300)
                }
            } else {
                cameraPreview
                captureControls
            }
        }
        .padding()
        .background(CaptureWindowOrientationReader(changed:tracker.updateInterfaceOrientation).allowsHitTesting(false))
        .preferredColorScheme(.dark)
        .onAppear {
            diagnostics.onDiscard = { [weak lab] lease in lab?.cancelDiagnosticsTransfer(lease) }
            diagnostics.onEnded = { [weak lab] result in lab?.sendSealedDiagnostics(result) }
            lab.pipeline = tracker
            lab.diagnostics = diagnostics
            lab.setForeground(phase == .active)
        }
        .onChange(of: phase) { _, next in
            lab.setForeground(next == .active)
            if next == .background { tracker.suspend() }
        }
        .sheet(isPresented: $showLab) { PhoneLabView(lab: lab, pipeline: tracker) }
#if !POSE_COUNTUP_VERIFICATION
        .sheet(isPresented: $showRuns) { runs }
        .sheet(isPresented: $showDiagnostics) { CaptureDiagnosticsSheet(model: diagnostics, pipeline: tracker) }
#endif
        .alert("PoseTrack", isPresented: Binding(get: { tracker.error != nil }, set: { if !$0 { tracker.error = nil } })) {
            Button("閉じる", role: .cancel) { tracker.error = nil }
        } message: { Text(tracker.error ?? "") }
        .statusBarHidden(false)
    }

    private var cameraPreview: some View {
        ZStack {
            Color.black
            if let preview = tracker.preview {
                Image(decorative: preview.image, scale: 1, orientation: .up)
                    .resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
                Skeleton(joints: preview.joints, frame: CGSize(width: preview.image.width, height: preview.image.height))
            } else if tracker.ready {
                ProgressView("映像を待機中").font(.footnote)
            }
            if !tracker.ready {
                Button("カメラを開始") { tracker.start() }.buttonStyle(.borderedProminent)
                    .disabled(tracker.switchingCamera)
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

    }

    private var captureControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tracker.ready ? (tracker.joints.isEmpty ? "姿勢を探索中" : "追跡中") : "カメラ停止中")
                .font(.footnote).foregroundStyle(.secondary)

            if tracker.ready {
                Text(tracker.captureLayout.landscape ? "撮影：横向き" : "撮影：縦向き")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("captureOrientation")
            }

            HStack(spacing: 6) {
                metric("入力 FPS", tracker.stats.camera.formatted(.number.precision(.fractionLength(1))))
                metric("推論 FPS", tracker.stats.pose.formatted(.number.precision(.fractionLength(1))))
                metric("最新 ms", tracker.stats.latency.formatted(.number.precision(.fractionLength(1))))
                metric("入力落ち", "\(tracker.stats.drops)")
            }.accessibilityIdentifier("metrics")

            HStack {
                Text("カメラ").font(.caption).foregroundStyle(.secondary)
                Picker("カメラ", selection: Binding(get: { tracker.frontCamera }, set: { tracker.setCamera(front: $0) })) {
                    Text("背面").tag(false)
                    Text("前面").tag(true)
                }.pickerStyle(.segmented)
                    .disabled(tracker.recording || tracker.saving || tracker.switchingCamera)
                    .accessibilityIdentifier("cameraSide")
            }
#if !POSE_COUNTUP_VERIFICATION
            HStack {
                Text("撮影").font(.caption).foregroundStyle(.secondary)
                Picker("撮影FPS", selection: Binding(get: { tracker.captureFPS }, set: { tracker.setCaptureRate($0) })) {
                    ForEach([30, 60, 120], id: \.self) { Text("\($0) FPS").tag($0) }
                }.pickerStyle(.segmented).disabled(tracker.ready || tracker.saving || tracker.switchingCamera)
                if tracker.ready && !tracker.recording && !tracker.saving {
                    Button("カメラ停止") { tracker.suspend() }.font(.caption)
                }
            }
            HStack {
                Text("推論上限").font(.caption).foregroundStyle(.secondary)
            Picker("推論上限", selection: Binding(get: { tracker.targetFPS }, set: { tracker.setRate($0) })) {
                ForEach([10, 20, 30], id: \.self) { Text("\($0) FPS").tag($0) }
            }.pickerStyle(.segmented).disabled(tracker.recording || tracker.saving)
            }

            Button {
                if tracker.recording { tracker.endRecording() } else { tracker.beginRecording() }
            } label: {
                Label(tracker.saving ? "保存中…" : tracker.recording ? "録画を停止" : "録画を開始",
                      systemImage: tracker.recording ? "stop.circle.fill" : "record.circle")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }.buttonStyle(.borderedProminent)
                .tint(tracker.recording ? .red : .mint)
                .disabled(!tracker.ready || tracker.saving || tracker.switchingCamera)
                .accessibilityIdentifier("record")
#endif
        }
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
                        Button("この録画を削除", role: .destructive) { pendingRunDeletion = run; showRunDeletion = true }
                            .disabled(tracker.recording || tracker.saving)
                    }
                }
            }.navigationTitle("記録")
                .toolbar { Button("閉じる") { showRuns = false } }
                .confirmationDialog("この録画の動画と計測情報を端末から削除しますか？", isPresented: $showRunDeletion,
                                    titleVisibility: .visible, presenting: pendingRunDeletion) { run in
                    Button("この録画を削除", role: .destructive) { tracker.discardRun(run); pendingRunDeletion = nil }
                    Button("キャンセル", role: .cancel) { pendingRunDeletion = nil }
                } message: { _ in Text("ローカル観測ログとMacのコピーは別に残ります。") }
        }
    }
}
