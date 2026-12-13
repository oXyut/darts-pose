# 無投球の観測ログ検証に使うビルド

この検証版は、3〜5 秒の無投球録画で、端末内の観測ログを保存・読戻し・削除できるか確認するためのもの。Mac への転送を確認する場合は、同じ収録のログを両端で照合する。1 ゲームの自動記録、投球ごとの距離・姿勢照合、画面・音声による助言、次ゲームでの履歴利用は未検証。

開始コミットは PR #34 の `dfa7e5eff9c4f83b020b4e3dfad7016ca37d30c5`。既存の #24 側の基点は `953a09316a4b7b4908e3f8adcba7f791c23f4266`。今回の作業は新しい worktree で行い、既存チェックアウトの Xcode 設定と未追跡ファイルを保った。reset、stash、clean、既存チェックアウトのブランチ切替、既存ブランチへのマージは行っていない。

## 検証版の識別と保存先

検証版では `POSE_DIAGNOSTICS_BUILD` を有効にする。通常版の Debug／Release 構成は維持し、iOS に Diagnostics 構成と PoseTrackDiagnostics scheme を追加した。Mac と iOS の画面先頭に「PoseTrack Diagnostics」と表示する。

| 対象 | 検証版 |
| --- | --- |
| Mac の bundle ID | `net.posetrack.mac.diagnostics` |
| iOS の bundle ID | `net.posetrack.device.diagnostics` |
| 端末を見つける Bonjour 名 | `pose-diag-lab`。通常版の `pose-sync-lab` とは接続しない |
| Mac の動画・収録情報 | `~/Documents/PoseTrackDiagnostics/PoseTrack-Lab-3/`。従来の 2 台画面を使う場合は同じ検証用親フォルダの `PoseTrack-Lab/` |
| Mac の観測ログ | `~/Library/Application Support/PoseTrackDiagnostics/PoseTrackCaptureDiagnostics/` |
| Mac の受信中の一時ログ | 同じ検証用 Application Support 配下の `PoseTrackTraceInbox/` |
| Mac の盤面基準 | 同じ検証用 Application Support 配下の `PoseTrack/BoardReference/` |
| iOS の動画・ログ | 新しい bundle ID のアプリ領域内。Documents と Application Support それぞれの `PoseTrackDiagnostics/` 配下 |
| 接続相手と API キーの Keychain 項目 | service 名に `.diagnostics` を付け、通常版と分ける |

保存済みの接続相手・盤面基準・権限は通常版から移さない。したがって、Mac 転送の試験前には検証版同士の接続と盤面の準備が必要になる。iOS 単体の保存試験には Mac 連携や盤面の準備は不要。

検証版では外部 AI の設定ボタンを無効にし、環境変数やセッションにキーを渡しても画像送信を開始できない。端末と Mac のローカル転送だけを対象とする。録画、骨格、実機データを GitHub や外部サービスへ添付しない。

## ビルドと合成試験

作業先は既存チェックアウトとは別の `darts-pose-diagnostics-prep` worktree。次のコマンドは合成試験とコンパイル・リンクだけを行い、アプリの起動・署名・インストール・録画は行わない。

```sh
cd /path/to/darts-pose-diagnostics-prep
bash tools/smoke-local-diagnostics.sh
bash tools/build-diagnostics.sh all
python3 tools/check-diagnostics-artifacts.py
```

出力はこの worktree の `DerivedData/Diagnostics/` に限定する。iOS の SwiftPM 作業先も同じフォルダ内に置く。今回のビルドでは、既存の固定版依存コードをコピーして使い、モデルの SHA-256 を照合した。MediaPipe は `1b9800ed7baddd397b888eaaaf0c841fe0358241`、BlazePose Lite は配布版 `/float16/1/` を維持する。モデルがない場合、ビルドスクリプトは固定 URL から取得し、チェックサムが一致する場合だけ使う。

| 生成物 | worktree 内の相対パス |
| --- | --- |
| Mac アプリ | `DerivedData/Diagnostics/PoseTrackDiagnosticsMac.app` |
| iOS アプリ | `DerivedData/Diagnostics/iOS/Build/Products/Diagnostics-iphoneos/PoseTrackDiagnostics.app` |
| 依存コード | `DerivedData/Diagnostics/SourcePackages/` |

2026 年 12 月 13 日、Xcode 27.2 で Mac arm64 と iPhoneOS arm64 のリンクが完了した。両アプリの bundle ID、表示名、Bonjour 宣言、実行ファイルの arm64 と署名なしを検査し、iOS のモデルも照合した。未署名なので、そのまま起動・実機インストールする段階には進めない。依存ライブラリに元から付いている署名と、今回のアプリへの署名は区別する。

観測保存・キュー・撮影通知・読戻し・受け入れ・ストリーム・交渉・盤面・接続の既存合成試験 14 本が通過した。追加の隔離試験では、検証ログを保存し直して読戻し・削除しても、同じ一時フォルダに置いた通常版の合成記録が残ることを確認した。通常版の保存先と接続名、検証版の外部 AI 送信拒否、検証フラグ付きの転送交渉も確認した。実機の保存速度や端末間通信が通ったことを示す結果ではない。

## 許可後の最小操作

最初は iOS 1 台で端末内保存を確認する。目安は、既存の署名手段で準備できる場合に 5〜10 分、録画そのものは 3〜5 秒。署名・インストール・アプリ起動・カメラ起動・録画は、実施する対象と範囲について明示的な許可を得てから進める。写真アプリや写真ライブラリは使わず、マイクも起動しない。

1. 別名の検証版を署名・インストールする。通常版を置き換えない。新しい証明書、プロファイル、端末設定、OS 権限の変更が必要なら、その場で止める。
2. 「PoseTrack Diagnostics」の画面を確認し、「ローカル観測ログ」を開く。既定で無効になっていることと、検証記録の件数を控える。
3. 次の 1 回だけ有効にし、投球せずに 3〜5 秒録画して停止する。録画中の追加操作は停止だけとする。
4. 保存結果が 1 件増え、次回の有効化が解除されたことを確認する。アプリを完全終了して開き直し、同じ記録の保存状態を確認する。
5. 今回の診断記録だけを破棄し、再起動後にも戻らないことを確認する。動画は診断記録とは別なので、この操作で削除されたとは扱わない。

Mac 転送まで同じ収録で確認する場合は、手順 3 の前に Mac と iPhone・iPad の検証版を準備する。検証版同士を接続し、正面／側面を割り当て、Mac と各端末で次の録画の観測保存・送信をそれぞれ許可する。盤面の準備が済んだら Mac から 3〜5 秒録画し、停止する。接続と盤面の準備に追加で 5〜10 分程度を見込む。端末内保存もこの収録で確認し、同じ目的の追加撮影は求めない。

停止後は最長 120 秒の転送待ちを確認し、Mac と端末の記録を収録 ID で照合する。Mac の検証版を終了して開き直し、読戻せたら Mac のコピーだけを削除する。端末側のログが残っていることを確認してから、各端末の今回の診断ログだけを削除する。動画・診断ログ・両端のコピーはそれぞれ別の保存物である。

## 中断する条件と残す結果

OS の権限要求、開発者モードや信頼設定の変更、署名・プロビジョニングの追加手続きが必要になった場合は止める。表示名が違う、保存が不明、ログが増えない、転送が終わらない、読戻せない、片側の削除を確かめられない場合も、その段階で止める。失敗時は端末と Mac の保存状態を分けて調べ、同じ録画で切り分けられるうちは撮り直さない。

結果にはソースのコミット、対象の検証版、各手順の合否または未検証、止まった箇所だけを残す。映像や関節座標、端末固有 ID、ペアリングコードは添付しない。既存の 30 秒上限は維持しており、カウントアップの通し試験前に扱う別課題である。

この文書と利用者向けの依頼文は、指定された [japanese-tech-writing](https://gist.github.com/k16shikano/fd287c3133457c4fd8f5601d34aa817d) の段落構成、主張の根拠、未検証の区別、冗長表現の規範で点検した。
