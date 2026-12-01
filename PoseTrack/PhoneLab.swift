import SwiftUI

final class PhoneLab: ObservableObject {
    @Published var code = ""
    @Published var status = "未接続"
    @Published var connected = false
    let peer = LabPeer()
    weak var pipeline: Pipeline?

    init() {
        peer.onReady = { [weak self] ok in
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
        peer.reset(); connected = false; status = "切断 · 録画済みデータは端末に残ります"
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
    var body: some View {
        NavigationStack {
            Form {
                Section("近距離テスト") {
                    Text("同じWi-FiのMacに、録画の開始・停止を許可します。撮影を明示的に開始済みの場合だけ動作し、この接続で撮影した記録だけMacに送ります。")
                    Text(pipeline.ready ? "iPhoneカメラ準備済み" : "先に本画面を閉じてカメラを開始してください")
                    TextField("Macの12文字コード", text: $lab.code).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button("このMacに接続") { lab.connect() }.disabled(!pipeline.ready || pipeline.recording || lab.connected)
                    Button("切断",role:.destructive) { lab.disconnect() }
                    Text(lab.status)
                }
            }.navigationTitle("Mac連携（検証）")
        }
    }
}
