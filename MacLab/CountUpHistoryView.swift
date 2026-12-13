import SwiftUI

/// Reads locally saved game summaries. Opening the window requires no capture permissions.
struct CountUpHistoryView: View {
    let history: CountUpHistory
    @Environment(\.dismiss) private var dismiss
    @State private var games: [CountUpHistory.Game] = []
    @State private var selectedID: UUID?
    @State private var loadFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if loadFailed {
                Text("カウントアップの履歴を読み込めませんでした。")
            } else if games.isEmpty {
                Text("保存済みのカウントアップはありません。")
            } else {
                Picker("ゲーム", selection: $selectedID) {
                    ForEach(games, id: \.gameID) { game in
                        Text(game.gameID.uuidString).tag(Optional(game.gameID))
                    }
                }
                if let game = games.first(where: { $0.gameID == selectedID }) {
                    gameSummary(game)
                }
            }
            HStack {
                Button("再読込", action: reload)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .onAppear(perform: reload)
    }

    private func gameSummary(_ game: CountUpHistory.Game) -> some View {
        let measurements = Dictionary(uniqueKeysWithValues: game.measurements.map { ($0.position, $0) })
        return VStack(alignment: .leading, spacing: 10) {
            Text("投順を確認できた投球 \(game.scoreRows.count) / \(CountUpCore.throwCount)")
            if let total = game.reconciledTotal {
                Text("採点表示と照合した合計 \(total) 点")
            } else {
                Text("合計は未照合")
            }
            if let live = game.live {
                if let coverage = live.coverage {
                    ForEach(coverage, id: \.view) { row in
                        Text(coverageText(row)).font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Text("元観測の期待枠を照合できません").font(.footnote).foregroundStyle(.secondary)
                }
            }
            List(game.scoreRows, id: \.position) { score in
                let row = measurements[score.position]
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(score.position.round) ラウンド \(score.position.throwInRound) 投目")
                        .font(.headline)
                    if let points = score.score.points {
                        Text("得点 \(points) 点")
                    } else {
                        Text("得点は未確定")
                    }
                    if let distance = row?.distance {
                        Text("中心距離 \(distance.distanceMM.formatted(.number.precision(.fractionLength(1)))) mm ± \(distance.uncertaintyMM.formatted(.number.precision(.fractionLength(1)))) mm")
                    } else {
                        Text("中心距離は未計測")
                    }
                    if let front = row?.front {
                        Text("正面の相対肘高 \(front.value.formatted(.number.precision(.fractionLength(2))))")
                    }
                    if let side = row?.side {
                        Text("側面の投影肘角度 \(side.value.formatted(.number.precision(.fractionLength(1))))°")
                    }
                }
            }
        }
    }

    private func coverageText(_ row: CountUpHistory.ViewCoverage) -> String {
        let view: String
        switch row.view {
        case .board: view = "盤面"
        case .front: view = "正面"
        case .side: view = "側面"
        }
        guard let expected = row.expectedSlots else { return view + "の期待枠は未確認" }
        var text = "\(view)の元観測 \(row.savedSlots) / \(expected) 枠"
        if row.documentedDrops > 0 { text += "、撮影欠落 \(row.documentedDrops) 枠" }
        if row.unverifiedSlots > 0 { text += "、時刻未照合 \(row.unverifiedSlots) 枠" }
        if let expectedEnd = row.lastExpectedMacSeconds, let savedEnd = row.lastSavedMacSeconds,
           expectedEnd - savedEnd >= 0.1 {
            let seconds = (expectedEnd - savedEnd).formatted(.number.precision(.fractionLength(1)))
            text += "、末尾 \(seconds) 秒不足"
        }
        return text
    }

    private func reload() {
        do {
            games = try history.games()
            if !games.contains(where: { $0.gameID == selectedID }) { selectedID = games.first?.gameID }
            loadFailed = false
        } catch {
            games = []
            loadFailed = true
        }
    }
}
