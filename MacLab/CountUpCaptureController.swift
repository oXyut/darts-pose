import Foundation
import Combine

/// Adapts the live session to ThreeControl's recorder and the presenter.
final class CountUpCaptureController: ObservableObject {
    @Published private(set) var projection: CountUpLiveSession.Projection?
    @Published private(set) var problems = [
        "実際の採点レイアウトと独立した照合値が必要です。",
        "着弾の探索範囲と、回収後の盤面補正を確認してください。",
        "側面端末の背景・探索範囲と、リリース時刻誤差の独立検証が必要です。"
    ]
    private var adapters: CountUpLiveAdapters?
    private var prepared: CountUpLiveSession.Preparation?
    private(set) var session: CountUpLiveSession?
    private var speaker: CountUpSpeech?
    private var lastSpoken: UUID?

    var onStop: ((CountUpLiveSession.End) -> Void)?
    var onDrain: (() -> Void)?

    let history = CountUpHistory(root: LabBuildScope.applicationSupportDirectory
        .appendingPathComponent("CountUp", isDirectory: true))

    static var nowUS: Int64 {
        Int64(exactly: (LabClock.now * 1_000_000).rounded(.down)) ?? 0
    }

    func install(_ adapters: CountUpLiveAdapters) {
        guard session == nil else { return }
        self.adapters = adapters
        prepared = nil
        problems = ["準備を確認してください。"]
    }

    func verify(commonReady: Bool, front: UUID?, side: UUID?) {
        prepared = nil
        guard let adapters else { return }
        guard commonReady else {
            problems = ["盤面補正、両端末の接続と時計同期を確認してください。"]
            return
        }
        do {
            let result = try adapters.prepare()
            problems = result.problems(nowUS: Self.nowUS, storageReady: prepareStorage())
            if result.connections[.front]?.id != front || result.connections[.side]?.id != side {
                problems.append("正面と側面の割当および現在の接続区間を確認してください。")
            }
            if problems.isEmpty { prepared = result }
        } catch {
            problems = ["入力の準備結果を読み込めませんでした。"]
        }
    }

    var ready: Bool { prepared != nil }

    func prepareRun(id: UUID, due: Double) throws {
        guard let prepared, let dueUS = Int64(exactly: (due * 1_000_000).rounded(.down)) else {
            throw CountUpLiveSession.Failure.invalidInput
        }
        session = try .init(scope: .init(gameID: id, recordingID: id), preparation: prepared,
                            history: history, storageReady: true, capturedAtUS: dueUS)
        projection = session?.projection
        lastSpoken = nil
    }

    func start() {
        guard let scope = session?.scope else { return }
        adapters?.start(scope) { [weak self] input in
            DispatchQueue.main.async { [weak self] in self?.receive(input, scope: scope) }
        }
        tick(scope: scope)
    }

    func stop(_ reason: CountUpLiveSession.End) {
        guard session != nil else { return }
        session?.stop(reason, at: Self.nowUS)
        speaker?.stop()
        projection = session?.projection
        adapters?.stop()
    }

    func abort() {
        session = nil
        prepared = nil
        projection = nil
    }

    func recover(captureFilesComplete: Bool) -> Bool {
        guard let session else { return false }
        defer {
            adapters?.finish()
            self.session = nil
            prepared = nil
        }
        do {
            _ = try session.save(captureFilesComplete: captureFilesComplete)
            return true
        } catch { return false }
    }

    func didExpose(_ presentation: CountUpHistory.Presentation, channel: CountUpHistory.Channel) {
        guard projection?.presentation == presentation else { return }
        let now = Self.nowUS
        guard now >= presentation.impactUS.upperBound else { return }
        try? history.recordFirstExposure(now...now, channel: channel, provenance: .appReported, for: presentation)
    }

    private func receive(_ input: CountUpLiveSession.Input, scope: CountUpLiveSession.Scope) {
        guard session?.scope == scope else { return }
        let before = session?.projection.end
        let now = Self.nowUS
        do { try session?.receive(input, at: now) }
        catch {
            if case .originals = input { session?.stop(.storageFailed, at: now) }
            else { session?.stop(.sourceFailed, at: now) }
        }
        publish(now)
        if let end = session?.projection.end, before == nil { onStop?(end) }
        if session?.didDrain == true { onDrain?() }
    }

    private func tick(scope: CountUpLiveSession.Scope) {
        guard session?.scope == scope, session?.projection.end == nil else { return }
        let now = Self.nowUS
        session?.tick(now)
        publish(now)
        if let end = session?.projection.end { onStop?(end); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.tick(scope: scope) }
    }

    private func publish(_ now: Int64) {
        projection = session?.projection
        guard let presentation = projection?.presentation, let end = projection?.speechDeadlineUS,
              end > now, projection?.end == nil else { speaker?.stop(); return }
        guard lastSpoken != presentation.advice.throwID else { return }
        lastSpoken = presentation.advice.throwID
        if speaker == nil { speaker = CountUpSpeech() }
        speaker?.speak(presentation.advice.audioText) { [weak self] in
            self?.didExpose(presentation, channel: .audio)
        }
    }

    private func prepareStorage() -> Bool {
        let support = LabBuildScope.applicationSupportDirectory
        let movie = ThreeCapturePurpose.countUp.recordingRoot(documents: LabBuildScope.documentsDirectory, applicationSupport: support)
        let root = history.archive.root
        let check = root.appendingPathComponent(".write-test-" + UUID().uuidString)
        do {
            try DiagnosticsProbeStorage.prepare(root: movie)
            try DiagnosticsProbeStorage.prepare(root: root)
            let space = try FileManager.default.attributesOfFileSystem(forPath: movie.path)[.systemFreeSize] as? NSNumber
            guard let space, space.int64Value >= CountUpLiveSession.minimumFreeBytes else { return false }
            try Data().write(to: check, options: .withoutOverwriting)
            try FileManager.default.removeItem(at: check)
            return true
        } catch { return false }
    }
}
