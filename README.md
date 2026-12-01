# PoseTrack · iPhoneフィジビリティ版

iPhoneの背面カメラで1人を撮影し、MediaPipe Pose Landmarker（BlazePose GHUM Lite）の骨格をリアルタイムに重ねるSwiftUIアプリ。推論は端末内。ダーツ判定、Jev、Bluetooth、音声、写真ライブラリ連携は含まない。動画は骨格を焼き込まない。座標と分けることで後から描画できる。

## 初回：Mac + iPhone

1. ZIPをMacで展開。Xcode（16以降）とiOS 17以降のiPhoneを用意する。初回のパッケージ解決とモデルの取得にはMacからインターネット接続が必要。
2. ターミナルで展開した `PoseTrack` フォルダを開き、次を実行する。

   ```sh
   ./tools/fetch-model.sh
   open PoseTrack.xcodeproj
   ```

   パッケージはGoogleのiOS 1.2.3リリースのコミットに固定済み。同パッケージの `-all_load` の制約に合わせ、セマンティックバージョンではなくリビジョン指定。モデルもGoogleのバージョン固定URLから取得する。CocoaPods不要。
3. Xcodeでターゲット **PoseTrack → Signing & Capabilities → Team** に自分のApple Accountのチームを選ぶ。チームがなければ **Xcode → Settings → Accounts** で追加。IDの重複を指摘された場合はBundle Identifierを自分用のものに変更する。iPhoneをMacに接続し、必要なら端末の「信頼」と開発者モードを承認する。
4. Xcode上部で実機を選んで **Run**。初回起動時に「カメラを開始」を押し、カメラだけを許可。アプリを起動できた後の撮影・推論はiPhone単体でできる。TestFlightやApp Storeへの配布はしていない。

## 最初の実機テスト

1. 縦置き・明るい場所で、1人が画面に入るようにする。右手を上げ、肩・肘・手首に骨格が重なることを確認する。
2. 20 FPS上限で録画開始。10秒動き、続けて2秒ほど画面外へ出る。録画停止。記録一覧から動画、座標、計測情報を同じフォルダに保存する。画面外の成功推論は空の joints。アプリ外への送信は明示的な共有操作だけ。
3. 撮影・出力の合格条件：MOVが開く、1人が映る間に姿勢行がある、画面外で骨格が消える、毎行の時刻が動画のフレームに対応する。以下で形式と対応を検査できる（動画検査にはffprobe、メタデータだけなら `--metadata-only`）。

   ```sh
   python3 tools/check-recording.py /path/to/exported-folder
   ```

4. フィジビリティの暫定目標：同じ構図で20 FPS上限、60秒を録画し、記録された推論出力が概ね15 FPS以上、動画と座標の検査を通る。10/20/30の上限でも各1回測る。判定できなければ条件と実測値を残す。録画を止めて保存を確認してから画面を閉じる。バックグラウンド動作や強制終了時の保存は保証しない。

## 形式

- `video.mov`: 縦位置、背面カメラ、H.264、無音。
- `landmarks.ndjson`: 1行1フレーム。 `t_ms` は録画タイムラインのカメラPTS基準。モデル処理終了時刻ではない。 `joints` は33点または空。 `i` はMediaPipeの番号。x/yは入力画像の幅・高さで正規化（画角外は範囲外になりうる）。zはモデルの相対奥行きでmmではない。visibility/presenceは欠けることがある。
- `run.json`: サイズ、推論上限、受信・ドロップ・結果件数など。画面の「最新 ms」は直近の推論呼出し所要時間で、カメラから表示までの遅延ではない。「入力落ち」は直近の集計区間のドロップ通知数。

MVPはAVCaptureVideoDataOutputのキュー上で書き込みとサンプリング済みの同期推論（MediaPipeのVIDEOモード）を行う。処理が間に合わない場合、AVFoundationに古い入力を捨てさせ、カウントする。LIVE_STREAMモード使用の主張ではない。結果が低いときは、録画と推論をキュー分離し、推論待ちを1枚に制限する設計を次に比較する。録画は端末内、OSバックアップや共有先の挙動は端末設定に従う。

## 検証状況

Linuxで、Xcodeプロジェクトの参照整合、scheme XML、モデル取得スクリプトのシェル構文、合成MOV＋NDJSONの時刻照合と異常検出を `tools/smoke-cloud.sh` で検証済み。Xcodeビルド、署名、カメラ、録画、FPSは未検証。テスト用合成データは実機の成果ではない。

参照: [Google Pose Landmarker](https://developers.google.com/edge/mediapipe/solutions/vision/pose_landmarker) · [iOS API](https://developers.google.com/edge/api/mediapipe/swift/vision/Classes/PoseLandmarker) · [固定したSwiftPM定義](https://github.com/google-ai-edge/mediapipe/blob/1b9800ed7baddd397b888eaaaf0c841fe0358241/Package.swift)
