import AVFoundation
import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

final class MacRecorder: NSObject {
    let camera = AVCaptureSession()
    let boardFeed = BoardFeed()
    private var queue: DispatchQueue { boardFeed.queue }
    private var format: CMFormatDescription?
    private var lastSampleHost: Double?
    private var readySent = false
    private var cameraRunningReturn: Double?
    private var cameraReadyFrame: Double?
    private var recording: MacRecording?
    var onReady: ((Bool) -> Void)?
    var onFinish: ((Bool) -> Void)?
    var onFileFinish: ((URL, Bool) -> Void)?
    var onEvidenceStorageFailure: ((URL) -> Void)?

    override init() {
        super.init()
        boardFeed.session = camera
        boardFeed.onSample = { [weak self] sample in self?.sample(sample) }
    }
    static func availableDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified).devices
    }
    func prepare(deviceID: String? = nil) {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            self.queue.async {
                guard ok, self.recording == nil else { self.ready(false); return }
                let device = deviceID.flatMap { id in Self.availableDevices().first { $0.uniqueID == id } }
                    ?? (deviceID == nil ? AVCaptureDevice.default(for: .video) : nil)
                guard let device, let input = try? AVCaptureDeviceInput(device: device) else { self.ready(false); return }
                self.readySent = false; self.format = nil; self.lastSampleHost = nil
                self.cameraReadyFrame = nil; self.cameraRunningReturn = nil
                if self.camera.isRunning { self.camera.stopRunning() }
                self.camera.beginConfiguration()
                self.camera.inputs.forEach { self.camera.removeInput($0) }
                guard self.camera.canAddInput(input) else { self.camera.commitConfiguration(); self.ready(false); return }
                self.camera.addInput(input)
                if self.camera.canSetSessionPreset(.hd1920x1080) { self.camera.sessionPreset = .hd1920x1080 }
                else if self.camera.canSetSessionPreset(.high) { self.camera.sessionPreset = .high }
                if !self.camera.outputs.contains(self.boardFeed.output) {
                    guard self.camera.canAddOutput(self.boardFeed.output) else { self.camera.commitConfiguration(); self.ready(false); return }
                    self.camera.addOutput(self.boardFeed.output)
                }
                self.camera.commitConfiguration(); self.camera.startRunning()
                self.cameraRunningReturn = LabClock.now
                // Readiness follows a real timestamped callback, not only isRunning.
            }
        }
    }
    func prepareRecording(at url: URL, requestedStart: Double, diagnosticDuration: Double? = nil,
                          mode: LabRecordingMode? = nil, completion: @escaping (Bool) -> Void) {
        let requested = LabClock.now
        queue.async {
            let ok: Bool
            do {
                guard self.camera.isRunning, self.recording == nil, let format = self.format,
                      let last = self.lastSampleHost, LabClock.now - last < 1 else { throw MacRecording.Failure.invalidPreparation }
                let duration = mode == .countUpEvidence ? EvidenceRecordingPolicy.duration : diagnosticDuration
                let diagnosticMovie = duration
                    .flatMap { DiagnosticCaptureWindow(start: requestedStart, duration: $0) }
                    .flatMap { DiagnosticMovieLimit(window: $0, captureClock: self.camera.synchronizationClock) }
                guard duration == nil || diagnosticMovie != nil else { throw MacRecording.Failure.invalidPreparation }
                self.recording = try MacRecording(url: url, format: format, requestedStart: requestedStart,
                    prepareRequested: requested, cameraRunning: self.cameraRunningReturn,
                    cameraReadyFrame: self.cameraReadyFrame, diagnosticMovie: diagnosticMovie,
                    evidenceRecording: mode == .countUpEvidence, now: { LabClock.now })
                ok = true
            } catch { ok = false }
            DispatchQueue.main.async { completion(ok) }
        }
    }
    func start(at url: URL, mode: LabRecordingMode? = nil) {
        let requested = LabClock.now
        queue.async {
            guard let recording = self.recording, recording.url == url, !recording.stopping else { self.finish(false, url: url); return }
            recording.commit(now: LabClock.now, requested: requested)
            let limit = recording.boundedMovie.map { max(0, $0.window.end_host_s_exclusive - LabClock.now) }
                ?? (mode == .countUp ? LabRecordingMode.countUpWriterLimitSeconds : 30)
            if mode == .countUpEvidence { self.monitorEvidence(recording) }
            self.queue.asyncAfter(deadline: .now() + limit) { [weak self, weak recording] in
                guard let self, let recording, self.recording === recording, !recording.stopping else { return }
                self.stopOnQueue()
            }
        }
    }
    func cancelPreparation(at url: URL) {
        queue.async {
            guard let recording = self.recording, recording.url == url, recording.evidence.saved_frames == 0 else { return }
            recording.cancelPreparation(); self.recording = nil
        }
    }
    private func sample(_ sample: CMSampleBuffer) {
        guard let host = LabClock.captureHostTime(sample.presentationTimeStamp, clock: camera.synchronizationClock) else {
            recording?.append(sample, host: nil, callback: LabClock.now)
            return
        }
        guard let format = sample.formatDescription else { return }
        self.format = format; lastSampleHost = host
        if !readySent { readySent = true; cameraReadyFrame = host; ready(true) }
        recording?.append(sample, host: host, callback: LabClock.now)
        if let recording, recording.evidence.evidence_storage_failure != nil { stopOnQueue() }
    }
    private func monitorEvidence(_ evidence: MacRecording) {
        guard recording === evidence, !evidence.stopping else { return }
        guard evidence.checkEvidenceStorage(at: LabClock.now) else { stopOnQueue(); return }
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak evidence] in
            if let self, let evidence { self.monitorEvidence(evidence) }
        }
    }
    func releaseCamera() { queue.async { if self.recording == nil { self.camera.stopRunning() } } }
    func stop() { let requested = LabClock.now; queue.async { self.stopOnQueue(requested: requested) } }
    private func stopOnQueue(requested: Double? = nil) {
        guard let recording, !recording.stopping else { return }
        let alreadyFailed = recording.evidence.evidence_storage_failure != nil
        if alreadyFailed { DispatchQueue.main.async { self.onEvidenceStorageFailure?(recording.url) } }
        recording.stop(now: requested ?? LabClock.now, executed: LabClock.now) {
            let finishedAt = LabClock.now
            self.queue.async {
                guard self.recording === recording else { return }
                let ok: Bool
                do {
                    try recording.persistEvidence(finishedAt: finishedAt)
                    ok = recording.writer.status == .completed && recording.evidence.saved_frames > 0
                        && recording.evidence.evidence_storage_failure != .transferLimit
                } catch { ok = false }
                if !alreadyFailed, recording.evidence.evidence_storage_failure != nil {
                    DispatchQueue.main.async { self.onEvidenceStorageFailure?(recording.url) }
                }
                self.recording = nil; self.finish(ok, url: recording.url)
            }
        }
    }
    private func ready(_ ok: Bool) { DispatchQueue.main.async { self.onReady?(ok) } }
    private func finish(_ ok: Bool, url: URL) { DispatchQueue.main.async { self.onFinish?(ok); self.onFileFinish?(url, ok) } }
}

final class Control: ObservableObject {
    @Published var code = ""
    @Published var status = "Macカメラの準備とペアリングをしてください"
    @Published var paired = false
    @Published var cameraReady = false
    @Published var busy = false
    @Published var canStop = false
    @Published var files: [String] = []
    @Published var phoneImage: CGImage?
    private var phonePreviewID = 0
    private var phonePreviewAllowed = false
    @Published var directory: URL?
    let peer = LabPeer()
    let recorder = MacRecorder()
    private var run: UUID?
    private var pings: [UUID:Double] = [:]
    private var postPings: [UUID:(t0:Double,folder:URL)] = [:]
    private var postBest: [URL:Double] = [:]
    private var results: [(Double,Double,Double)] = []
    private var offset: Double?
    private var macSaved = false
    private var started = false
    private var phoneArmed = false
    private var macPrepared = false
    private let expected = Set(["landmarks.ndjson","run.json","video.mov"])
    var canStart: Bool { paired && cameraReady && offset != nil && !busy }

    init() {
        peer.onReady = { [weak self] ok in
            guard let self else { return }
            self.paired = ok
            if !ok { self.phoneImage = nil; self.phonePreviewAllowed = false }
            if ok { self.code = ""; self.sync() }
            else { self.offset = nil; self.status = self.busy ? "切断 · 各端末で録画を続けます（最長30秒）" : "iPhoneとの接続が切れました" }
        }
        peer.onError = { [weak self] in self?.status = $0 }
        peer.onMessage = { [weak self] in self?.receive($0) }
        peer.onPreview = { [weak self] bytes in self?.showPreview(bytes) }
        peer.onFile = { [weak self] in self?.receiveFile($0,$1) }
        recorder.onReady = { [weak self] ok in self?.cameraReady = ok; if !ok { self?.status = "Macカメラの準備に失敗。カメラ権限を確認してください。" } }
        recorder.onFinish = { [weak self] ok in
            guard let self else { return }
            self.macSaved = ok
            self.canStop = false
            if !ok { self.status = "Mac動画の保存に失敗。iPhoneの記録は独立して保存されます。" }
            else { self.checkComplete() }
        }
    }
    private func showPreview(_ jpeg: Data) {
        guard paired, phonePreviewAllowed, !busy,
              let source = CGImageSourceCreateWithData(jpeg as CFData,nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...256).contains(w), (1...448).contains(h),
              let image = CGImageSourceCreateImageAtIndex(source,0,nil)
        else { return }
        phonePreviewID += 1
        let tag = phonePreviewID
        phoneImage = image
        DispatchQueue.main.asyncAfter(deadline:.now()+2) { if self.phonePreviewID == tag { self.phoneImage = nil } }
    }

    func pair() {
        guard !busy else { return }
        paired = false; offset = nil; phoneImage = nil; phonePreviewAllowed = false
        code = (0..<6).map { _ in String(format:"%02X", UInt8.random(in:0...255)) }.joined()
        peer.host(code:code); status = "iPhone側でこのコードを入力してください"
    }
    func sync() {
        offset = nil; pings = [:]; results = []
        status = "時刻差を測定中"
        for i in 0..<5 {
            DispatchQueue.main.asyncAfter(deadline:.now()+Double(i)*0.12) {
                guard self.paired else { return }
                let id = UUID(), now = LabClock.now
                self.pings[id] = now
                self.peer.send(.init(kind:"ping",id:id,a:now))
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.5) {
            if self.offset == nil && self.paired { self.status = "時刻差を測れませんでした。再計測を押してください。" }
        }
    }
    private func receive(_ m: LabMessage) {
        if m.kind == "preview-on" { phonePreviewAllowed = true; return }
        if m.kind == "preview-off" { phonePreviewAllowed = false; phoneImage = nil; return }
        if m.kind == "pong", let id = m.id, let post = postPings.removeValue(forKey:id) {
            if let b = m.b, let c = m.c, let best = LabClock.estimate(post.t0,b,c,LabClock.now),
               best.rtt < postBest[post.folder,default:.infinity] {
                postBest[post.folder] = best.rtt
                let meta = ["phone_minus_mac_s":best.offset,"best_rtt_s":best.rtt,
                            "mac_probe_midpoint_host_s": (post.t0+LabClock.now)/2]
                if let data = try? JSONEncoder().encode(meta) {
                    try? data.write(to:post.folder.appendingPathComponent("post-sync.json"),options:.atomic)
                }
            }
            return
        }
        if m.kind == "pong", let id = m.id, let t0 = pings.removeValue(forKey:id), let b = m.b, let c = m.c,
           let estimate = LabClock.estimate(t0,b,c,LabClock.now) {
            results.append((estimate.offset,estimate.rtt,(t0+LabClock.now)/2))
            if let best = results.min(by:{$0.1 < $1.1}) {
                offset = best.0
                status = String(format:"接続済み · 最短往復 %.1f ms（映像の同期誤差ではありません）",best.1*1000)
            }
            return
        }
        guard let run, run == m.id else { return }
        if m.kind == "armed" { phoneArmed = true }
        if m.kind == "rejected" || m.kind == "failed" {
            status = "iPhoneは録画を完了できませんでした"
            if !started { busy = false; self.run = nil }
        }
    }
    func begin() {
        guard canStart, let offset, let best = results.min(by:{$0.1 < $1.1}) else { return }
        let id = UUID(), due = LabClock.now + 3
        let folder = LabBuildScope.documentsDirectory.appendingPathComponent("PoseTrack-Lab",isDirectory:true)
            .appendingPathComponent(id.uuidString,isDirectory:true)
        do {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let meta = ["mac_requested_start_host_s":due,"phone_requested_start_host_s":due+offset,"best_rtt_s":best.1,"phone_minus_mac_s":offset,"mac_probe_midpoint_host_s":best.2]
            try JSONEncoder().encode(meta).write(to:folder.appendingPathComponent("sync-request.json"),options:.atomic)
        } catch { status = "保存先を作成できませんでした"; return }
        directory = folder; files = []; macSaved = false; started = false; phoneArmed = false
        run = id; busy = true; phoneImage = nil; macPrepared = false
        let movie = folder.appendingPathComponent("mac.mov")
        recorder.prepareRecording(at: movie, requestedStart: due) { [weak self] ok in
            guard let self else { return }
            guard self.run == id else { self.recorder.cancelPreparation(at: movie); return }
            self.macPrepared = ok
        }
        guard peer.send(.init(kind:"start",id:id,a:due+offset)) else { busy = false; run = nil; return }
        status = "3秒後に開始予定。iPhoneの準備応答を待っています"
        DispatchQueue.main.asyncAfter(deadline:.now()+max(0,due-LabClock.now)) {
            guard self.run == id else { return }
            guard self.phoneArmed && self.macPrepared else {
                self.recorder.cancelPreparation(at: movie)
                self.peer.send(.init(kind:"stop",id:id))
                self.busy = false; self.run = nil; self.status = "準備応答なし。Mac録画は開始しませんでした"; return
            }
            self.started = true; self.canStop = true; self.status = "収録中 · 最長30秒"
            self.recorder.start(at:folder.appendingPathComponent("mac.mov"))
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+90) {
            guard self.run == id && self.busy else { return }
            self.busy = false; self.canStop = false; self.run = nil
            self.status = "検証を終了: 未受信のファイルがあります。端末側の記録を確認してください。"
        }
    }
    func stop() {
        guard canStop, let run else { return }
        canStop = false
        recorder.stop(); peer.send(.init(kind:"stop",id:run))
        status = "保存と転送を待っています"
    }
    private func receiveFile(_ name: String,_ source: URL) {
        guard let run, let directory, name.hasPrefix(run.uuidString+"-") else { return }
        let file = String(name.dropFirst(run.uuidString.count+1))
        guard expected.contains(file), !files.contains(file) else { return }
        do {
            let bytes = try source.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            guard bytes > 0, bytes <= (file == "video.mov" ? 512_000_000 : 12_000_000) else { return }
            try FileManager.default.copyItem(at:source,to:directory.appendingPathComponent("iphone-"+file))
            files = files + [file]
            if Set(files) == expected { peer.send(.init(kind:"received",id:run)) }
            checkComplete()
        } catch { status = "iPhoneのファイルを保存できませんでした" }
    }
    private func checkComplete() {
        guard run != nil, macSaved, Set(files) == expected else { return }
        busy = false; run = nil; status = "両方の録画を保存済み。同期精度は別途測定してください。"
        if let directory, paired { probeAfterTransfer(directory) }
    }

    private func probeAfterTransfer(_ folder: URL) {
        for i in 0..<5 {
            DispatchQueue.main.asyncAfter(deadline:.now()+Double(i)*0.12) {
                guard self.paired, self.directory == folder, !self.busy else { return }
                let id = UUID(), now = LabClock.now
                self.postPings[id] = (now,folder)
                self.peer.send(.init(kind:"ping",id:id,a:now))
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+2) {
            self.postPings = self.postPings.filter { $0.value.folder != folder }
            self.postBest.removeValue(forKey:folder)
        }
    }
}

struct MacCameraView: NSViewRepresentable {
    let session: AVCaptureSession
    final class Container: NSView {
        let preview = AVCaptureVideoPreviewLayer()
        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            preview.frame = bounds
            CATransaction.commit()
        }
    }
    func makeNSView(context: Context) -> Container {
        let view = Container()
        view.wantsLayer = true
        view.preview.session = session
        view.preview.videoGravity = .resizeAspect
        view.layer?.addSublayer(view.preview)
        return view
    }
    func updateNSView(_ view: Container, context: Context) { view.needsLayout = true }
}

@main
struct PoseMacLab: App {
#if POSE_COUNTUP_VERIFICATION
    var body: some Scene {
        WindowGroup("PoseTrack · 1ゲーム照合") {
            CountUpEvidenceLabView().frame(minWidth: 760, minHeight: 400)
        }
    }
#else
    @StateObject var lab = Control()
    @State private var selectedReview: ReviewSelection?

    private struct ReviewSelection: Identifiable {
        let folder: URL
        var id: URL { folder }
    }

    private func chooseReview() {
        let panel = NSOpenPanel()
        panel.title = "録画済みのセッションを選択"
        panel.prompt = "同期再生"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = LabBuildScope.documentsDirectory.appendingPathComponent("PoseTrack-Lab", isDirectory: true)
        if panel.runModal() == .OK, let folder = panel.url {
            selectedReview = ReviewSelection(folder: folder)
        }
    }

    var body: some Scene {
        WindowGroup("PoseTrack · 3台収録", id:"three-lab") {
            ThreeLabView().frame(minWidth:860,minHeight:500)
        }
        WindowGroup("PoseTrack · 盤面動画の計測", id:"board-review") {
            OfflineBoardReviewWindow().frame(minWidth:950,minHeight:650)
        }
        WindowGroup("PoseTrack · 2台収録（従来）", id:"two-lab") {
            VStack(alignment:.leading,spacing:14) {
                Text("Mac × iPhone 収録ラボ").font(.largeTitle.bold())
                Text("同一ネットワークで接続。カメラ映像は録画中に配信しません。").foregroundStyle(.secondary)
                HStack {
                    Button(lab.cameraReady ? "Macカメラ準備済み" : "Macカメラを準備") { lab.recorder.prepare() }.disabled(lab.cameraReady)
                    Button("接続コードを表示") { lab.pair() }.disabled(lab.busy)
                    if !lab.code.isEmpty { Text(lab.code).monospaced().textSelection(.enabled) }
                }
                HStack {
                    Button("3秒後に両方を録画") { lab.begin() }.buttonStyle(.borderedProminent).disabled(!lab.canStart)
                    Button("停止して回収") { lab.stop() }.disabled(!lab.canStop)
                    Button("時刻差を再計測") { lab.sync() }.disabled(!lab.paired || lab.busy)
                }
                HStack(spacing:12) {
                    previewTile("Macカメラ") {
                        if lab.cameraReady { MacCameraView(session:lab.recorder.camera) }
                        else { Text("Macカメラを準備してください").font(.caption) }
                    }
                    previewTile("iPhoneカメラ") {
                        if let img = lab.phoneImage {
                            Image(decorative:img,scale:1,orientation:.up).resizable().scaledToFit()
                        } else {
                            Text(lab.busy ? "録画・保存中はプレビュー休止" : lab.paired ? "iPhoneで確認用映像の共有をオン" : "iPhoneとの接続待ち").font(.caption)
                        }
                    }
                }
                Text(lab.status)
                HStack {
                    Button("今回の録画を同期再生") {
                        if let folder = lab.directory { selectedReview = ReviewSelection(folder: folder) }
                    }.disabled(lab.busy || lab.directory == nil || lab.files.count != 3)
                    Button("過去の録画を同期再生…") { chooseReview() }.disabled(lab.busy)
                }
                if let dir = lab.directory {
                    HStack {
                        Button("Finderで記録を確認") { NSWorkspace.shared.open(dir) }
                        if !lab.files.isEmpty { Text("iPhone: \(lab.files.count) / 3").monospacedDigit() }
                    }
                }
                Spacer(minLength:0)
                Text("録画は最大30秒。実際に両映像が何ms揃うかは、同じ光の合図を撮影して検証します。").font(.footnote).foregroundStyle(.secondary)
            }.padding(24).frame(minWidth:680,minHeight:510)
                .sheet(item: $selectedReview) { SyncReviewSheet(folder: $0.folder) }
        }
    }

    private func previewTile<Content: View>(_ title: String,@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text(title).font(.subheadline.bold())
            ZStack {
                Color.black
                content().foregroundStyle(.white)
            }.frame(maxWidth:.infinity).frame(height:235).clipShape(RoundedRectangle(cornerRadius:10))
        }
    }
#endif
}
