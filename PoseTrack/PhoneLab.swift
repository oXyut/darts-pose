import SwiftUI
import Combine
import ImageIO
import UniformTypeIdentifiers

final class PhoneLab: ObservableObject {
    @Published var code = ""
    @Published var status = "未接続"
    @Published var connected = false
    @Published private(set) var previewSharing = false
    let peer = LabPeer()
    private var subscription: AnyCancellable?
    private let imageQueue = DispatchQueue(label:"phone.preview.jpeg",qos:.utility)
    private var previewInFlight = false
    private var previewEpoch = 0
    private var lastPreview = 0.0
    weak var pipeline: Pipeline? {
        didSet { subscription = pipeline?.$preview.sink { [weak self] frame in
            if let frame { self?.sendFrame(frame.image) }
        } }
    }

    func setPreview(_ on: Bool) {
        let enabled = on && connected
        guard previewSharing != enabled else { return }
        previewSharing = enabled
        previewEpoch += 1
        peer.send(.init(kind:enabled ? "preview-on" : "preview-off"))
    }

    private func sendFrame(_ image: CGImage) {
        guard previewSharing, connected, pipeline?.recording == false, pipeline?.saving == false,
              !previewInFlight, LabClock.now - lastPreview >= 0.333 else { return }
        previewInFlight = true; lastPreview = LabClock.now
        let epoch = previewEpoch
        imageQueue.async {
            let factor = min(256.0/Double(image.width),448.0/Double(image.height),1)
            let w = max(1,Int(Double(image.width)*factor)), h = max(1,Int(Double(image.height)*factor))
            let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
            ctx?.interpolationQuality = .medium
            ctx?.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            let bytes = NSMutableData()
            var jpeg: Data?
            if let small = ctx?.makeImage(), let dest = CGImageDestinationCreateWithData(bytes,UTType.jpeg.identifier as CFString,1,nil) {
                CGImageDestinationAddImage(dest,small,[kCGImageDestinationLossyCompressionQuality:0.45] as CFDictionary)
                if CGImageDestinationFinalize(dest), bytes.length <= LabPeer.previewLimit { jpeg = bytes as Data }
            }
            DispatchQueue.main.async {
                self.previewInFlight = false
                guard self.previewEpoch == epoch, self.previewSharing, self.connected,
                      self.pipeline?.recording == false, self.pipeline?.saving == false, let jpeg else { return }
                self.peer.sendPreview(jpeg)
            }
        }
    }

    init() {
        peer.onReady = { [weak self] ok in
            if !ok { self?.setPreview(false) }
            self?.connected = ok
            self?.status = ok ? "接続済み · カメラ準備状態を照会できます" : "切断 · 録画済みデータは端末に残ります"
        }
        peer.onError = { [weak self] message in self?.status = message }
        peer.onMessage = { [weak self] m in self?.receive(m) }
    }
    func connect() {
        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard cleaned.count == 12, cleaned.allSatisfy({ "0123456789ABCDEF".contains($0) }) else {
            status = "Macの12文字コードを入力してください"; return
        }
        connected = false; status = "Macを検索中"
        peer.join(code: cleaned); code = ""
    }
    func disconnect() {
        setPreview(false); peer.reset(); connected = false; status = "切断 · 録画済みデータは端末に残ります"
    }
    private func receive(_ m: LabMessage) {
        guard connected, let pipeline, let id = m.id else { return }
        switch m.kind {
        case "ping":
            let receipt = LabClock.now
            guard let t0 = m.a else { return }
            peer.send(.init(kind: "pong", id: id, a: t0, b: receipt, c: LabClock.now))
        case "start":
            guard let due = m.a else { return }
            pipeline.labStart(id: id, due: due, accepted: { [weak self] ok in
                self?.status = ok ? "Macから録画を予約しました" : "録画を予約できません。カメラの準備状態を確認してください。"
                self?.peer.send(.init(kind: ok ? "armed" : "rejected", id: id))
            }, completed: { [weak self] folder in
                guard let self else { return }
                guard let folder else { self.status = "録画は保存できませんでした"; self.peer.send(.init(kind:"failed",id:id)); return }
                guard self.connected else { self.status = "端末に保存済み · Mac未転送"; return }
                self.status = "端末に保存済み · Macに転送中"
                for file in ["landmarks.ndjson" , "run.json", "video.mov"] {
                    self.peer.share(folder.appendingPathComponent(file), name: id.uuidString + "-" + file)
                }
            })
        case "stop":
            pipeline.labStop(id: id)
        case "received":
            status = "Macで3ファイルの受信を確認"
        default: break
        }
    }
}

struct PhoneLabView: View {
    @ObservedObject var lab: PhoneLab
    @ObservedObject var pipeline: Pipeline
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("近距離テスト") {
                    Text("同じWi-FiのMacに、録画の開始・停止を許可します。撮影を明示的に開始済みの場合だけ動作し、この接続で撮影した記録だけMacに送ります。")
                    if pipeline.ready { Text("iPhoneカメラ準備済み") }
                    else { Button("カメラを開始") { pipeline.start() } }
                    TextField("Macの12文字コード", text: $lab.code).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button("このMacに接続") { lab.connect() }.disabled(!pipeline.ready || pipeline.recording || lab.connected)
                    Toggle("確認用映像をMacに共有",isOn:Binding(get:{ lab.previewSharing },set:{ lab.setPreview($0) }))
                        .disabled(!lab.connected || !pipeline.ready)
                    Text("低フレームレートの構図確認用です。録画・保存中は一時停止します。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("切断",role:.destructive) { lab.disconnect() }
                    Text(lab.status)
                }
            }.navigationTitle("Mac連携（検証）")
                .toolbar { ToolbarItem(placement:.cancellationAction) { Button("閉じる") { dismiss() } } }
        }
    }
}
