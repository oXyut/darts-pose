import SwiftUI
import Foundation

@MainActor
final class CaptureDiagnosticsModel: ObservableObject {
    @Published private(set) var status = "初期設定：無効"
    @Published private(set) var warning: String?
    @Published private(set) var takes: [CaptureTraceOwner.State] = []
    @Published private(set) var busy = false
    private let maintenance = DispatchQueue(label: "PoseTrack.LocalTraceMaintenance", qos: .utility)
    private weak var requestedPipeline: Pipeline?
    var onDiscard: ((CaptureTraceOwner.Lease) -> Void)?
    var onEnded: ((CaptureTraceOwner.State) -> Void)?

    nonisolated func makeProbePump(onFailure: @escaping () -> Void) throws -> CaptureTraceSessionPump {
        let owner = try CaptureTraceOwner(applicationSupport: LabBuildScope.applicationSupportDirectory, optedIn: true)
        return CaptureTraceSessionPump(owner: owner) { [weak self] update in
            DispatchQueue.main.async {
                self?.show(update)
                if update == .failed { onFailure() }
            }
        }
    }

    func arm(_ pipeline: Pipeline) {
        guard !busy, !pipeline.diagnosticsArmed, !pipeline.recording, !pipeline.saving else { return }
        busy = true
        requestedPipeline = pipeline
        maintenance.async { [weak self] in
            do {
                let owner = try CaptureTraceOwner(applicationSupport: LabBuildScope.applicationSupportDirectory, optedIn: true)
                let pump = CaptureTraceSessionPump(owner: owner) { [weak self] update in
                    DispatchQueue.main.async { self?.show(update) }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let pipeline = self.requestedPipeline else { self.busy = false; return }
                    self.requestedPipeline = nil
                    pipeline.setCaptureObservationPump(pump) { accepted in
                        self.status = accepted ? "次の録画1回のみ保存します" : "録画準備中のため変更できません"
                        self.busy = false
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.requestedPipeline = nil
                    self?.status = "この端末に診断の保存先を準備できませんでした"
                    self?.busy = false
                }
            }
        }
    }

    func disarm(_ pipeline: Pipeline) {
        guard !busy else { return }
        busy = true
        pipeline.setCaptureObservationPump(nil) { accepted in
            self.status = accepted ? "無効" : "録画準備中のため変更できません"
            self.busy = false
        }
    }

    func reload() {
        maintenance.async {
            do {
                let owner = try CaptureTraceOwner(applicationSupport: LabBuildScope.applicationSupportDirectory,
                                                  optedIn: true, createIfMissing: false)
                let takes = try owner.retained().sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
                DispatchQueue.main.async { self.takes = takes }
            } catch CaptureTraceOwner.Failure.missingSession {
                DispatchQueue.main.async { self.takes = [] }
            } catch {
                DispatchQueue.main.async { self.status = "保管記録を読み込めませんでした" }
            }
        }
    }

    func discard(_ take: CaptureTraceOwner.State) {
        guard !busy else { return }
        onDiscard?(take.lease)
        busy = true
        maintenance.async {
            do {
                let owner = try CaptureTraceOwner(applicationSupport: LabBuildScope.applicationSupportDirectory,
                                                  optedIn: true, createIfMissing: false)
                try owner.discard(take.lease)
                DispatchQueue.main.async {
                    self.busy = false
                    self.status = "選択した診断記録を破棄しました"
                    self.reload()
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.status = "破棄を完了できませんでした。診断データは共有されません"
                    self.reload()
                }
            }
        }
    }

    private func show(_ update: CaptureTraceSessionPump.Update) {
        switch update {
        case .recording:
            status = "この端末に観測を記録中"
            warning = nil
        case .loss:
            status = "診断の一部を保存できません。録画は続けられます"
            warning = status
        case .ended(let result):
            status = Self.label(result)
            warning = result.persistence != .sealed ? status : nil
            onEnded?(result)
            reload()
        case .failed:
            status = "診断の保存結果を確認できません"
            warning = status
            reload()
        }
    }

    static func label(_ record: CaptureTraceOwner.State) -> String {
        let prefix: String
        switch record.end {
        case .open: prefix = "録画結果未確認"
        case .finished: prefix = "録画終了"
        case .failed: prefix = "録画エラー"
        case .cancelled: prefix = "録画中断"
        }
        switch record.persistence {
        case .open: return "\(prefix)／保存確定なし"
        case .unsealed:
            let cause: String
            switch record.sealProblem {
            case .queueSaturated: cause = "（保存処理が追いつきませんでした）"
            case .chunkWriteFailed: cause = "（端末への書き込みに失敗）"
            case .sourceEndMissing: cause = "（観測終了を確認できません）"
            default: cause = ""
            }
            return "\(prefix)／部分記録・保存確定なし" + cause
        case .sealed:
            return "\(prefix)／" + (record.observationsIncomplete == true ? "観測に欠測・判定不能あり" : "観測ログを保存済み")
        }
    }
}

struct CaptureDiagnosticsSheet: View {
    @ObservedObject var model: CaptureDiagnosticsModel
    @ObservedObject var pipeline: Pipeline
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDiscard: CaptureTraceOwner.State?
    @State private var showDiscard = false

    var body: some View {
        NavigationStack {
            Form {
                Section("次の録画") {
                    Text("有効にした次の1回だけ、関節座標・撮影時刻・欠測の理由をこの端末内に保存します。録画や音声の取得範囲は変えません。この設定だけではMacへの転送は行いません。バックアップの対象外です。")
                    if pipeline.diagnosticsArmed {
                        Button("次の録画では保存しない") { model.disarm(pipeline) }
                    } else {
                        Button("次の録画1回だけローカル保存を有効にする") { model.arm(pipeline) }
                    }
                    Text(model.status).font(.footnote)
                }
                .disabled(pipeline.recording || pipeline.saving || model.busy)

                Section("この端末の診断記録") {
                    if model.takes.isEmpty { Text("保管中の診断記録はありません。") }
                    ForEach(model.takes, id: \.lease) { take in
                        VStack(alignment: .leading, spacing: 6) {
                            if let date = take.startedAt {
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                            }
                            Text(CaptureDiagnosticsModel.label(take)).font(.footnote)
                            Button("この診断記録を破棄", role: .destructive) {
                                pendingDiscard = take
                                showDiscard = true
                            }
                                .disabled(pipeline.recording || pipeline.saving || model.busy)
                        }
                    }
                }
            }
            .navigationTitle("ローカル観測ログ")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } } }
            .onAppear { model.reload() }
            .confirmationDialog("この診断記録を端末から削除しますか？",
                                isPresented: $showDiscard, titleVisibility: .visible, presenting: pendingDiscard) { take in
                Button("診断記録を破棄", role: .destructive) {
                    model.discard(take)
                    pendingDiscard = nil
                }
                Button("キャンセル", role: .cancel) { pendingDiscard = nil }
            } message: { _ in Text("動画や採点履歴は削除しません。") }
        }
    }
}
