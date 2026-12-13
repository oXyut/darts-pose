import AVFoundation
import SwiftUI

struct CountUpLiveView: View {
    let projection: CountUpLiveSession.Projection
    let didShow: (CountUpHistory.Presentation) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(phase).font(.headline)
            if let position = projection.position {
                Text("\(position.round) ラウンド \(position.throwInRound) 投目")
                if let points = projection.points {
                    Text("得点 \(points) 点")
                } else {
                    Text("得点は未確定")
                }
                if let distance = projection.measurement?.distance {
                    Text("中心距離 \(format(distance.distanceMM)) mm ± \(format(distance.uncertaintyMM)) mm")
                } else {
                    Text("中心距離は未計測")
                }
                HStack {
                    Text(projection.measurement?.front.map { "正面の相対肘高 \(format($0.value))" } ?? "正面姿勢は未計測")
                    Text(projection.measurement?.side.map { "側面の投影肘角度 \(format($0.value))°" } ?? "側面姿勢は未計測")
                }
            }
            if let presentation = projection.presentation {
                Text(presentation.advice.screenText)
                    .id(presentation.advice.throwID)
                    .onAppear { didShow(presentation) }
            } else if let assessment = projection.assessment {
                let counts = assessment.statistics
                Text("比較の確定投は肘が低め \(counts.lowerElbow.verifiedThrowIDs.count) 投、高め \(counts.higherElbow.verifiedThrowIDs.count) 投")
                Text(why(assessment))
            }
            if projection.position != nil {
                Text("このゲームの助言提示試行 \(projection.presentationCount) 回")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var phase: String {
        if let end = projection.end {
            switch end {
            case .finish: return "Finishを確認しました"
            case .operatorStopped: return "操作により収録を停止しました"
            case .sourceFailed: return "入力が途切れたため停止しました"
            case .captureFailed: return "録画の異常で停止しました"
            case .storageFailed: return "元観測を保存できず停止しました"
            case .startTimeout: return "ゲーム開始を確認できず停止しました"
            case .gameTimeout: return "12分以内にFinishを確認できず停止しました"
            }
        }
        switch projection.phase {
        case .waitingForStart: return "DARTSLIVE Homeのゲーム開始を待っています"
        case .collecting: return "矢の回収中"
        case .awaitingFinish: return "Finishを待っています"
        default: return "カウントアップを計測中"
        }
    }

    private func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1...2)))
    }

    private func why(_ assessment: CountUpIntegration.Assessment) -> String {
        switch assessment.statistics.decision {
        case .provisionalTrial:
            return "同じ助言の提示記録があるか、この投球の計測・期限の条件がそろっていません。"
        case .withheld(let reasons):
            return reasons.map {
                switch $0 {
                case .insufficientVerifiedThrows: return "確定投が各群に3投そろっていません。"
                case .unboundedCandidateDistances: return "候補投に距離の範囲を確定できないものがあります。"
                case .differenceMayReverseOrVanish: return "誤差を含めると距離差が消えるか、向きが変わる可能性があります。"
                case .differenceMayBeTooSmall: return "誤差を含む距離差が10 mmを超えると確認できません。"
                }
            }.joined()
        }
    }
}

/// The synthesizer reports dispatch only. Audible end requires independent evidence.
final class CountUpSpeech: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    private var onStart: (() -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, onStart: @escaping () -> Void) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ja-JP")
        current = utterance
        self.onStart = onStart
        synthesizer.speak(utterance)
    }

    func stop() {
        current = nil
        onStart = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.current === utterance else { return }
            self.onStart?()
        }
    }
}

struct CountUpControls: View {
    @ObservedObject var controller: CountUpCaptureController
    let busy: Bool
    let verify: () -> Void
    let start: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button("カウントアップの準備を確認", action: verify).disabled(busy)
                Button("カウントアップを収録", action: start).disabled(busy || !controller.problems.isEmpty)
            }
            ForEach(controller.problems, id: \.self) { reason in
                Text(reason).font(.footnote).foregroundStyle(.secondary)
            }
            if let projection = controller.projection {
                CountUpLiveView(projection: projection) { controller.didExpose($0, channel: .screen) }
            }
        }
    }
}
