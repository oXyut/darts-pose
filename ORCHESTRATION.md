# Mac × iPhone 録画検証
このブランチは方式検証。単体版のアプリを上書きしないよう、このブランチのiPhone版は別アプリID（PoseTrack Lab）を使う。

1. Macで `./tools/build-mac-lab.sh` を実行し、`open DerivedData/PoseMacLab.app` で開く。Macアプリのカメラ許可を出してから「Macカメラを準備」。
2. 同じWi-Fiに置いたiPhoneに、このブランチのiOS版をXcodeのPersonal Teamで署名・Run。PoseTrack Labでカメラ開始。最初は30 FPS。Macで表示した一時コードを「Mac連携」に入力し、ローカルネットワークを許可。両端末を前面に置く。構図を確認する場合はiPhone側で「確認用映像をMacに共有」をオン。MacとiPhoneの欄で映る範囲を確認し、連携画面は「閉じる」で戻れる。
3. Macで「3秒後に両方を録画」。iPhoneから準備済み応答が来た場合だけMacも開始。5秒ほどして「停止して回収」。どちらも最長30秒でローカル停止する。切断時はiPhone側の履歴に元データが残る。転送の自動再開は未実装。
4. Finderを開くボタンで、セッションごとの `mac.mov`、`iphone-video.mov`、`iphone-landmarks.ndjson`、`iphone-run.json`、`sync-request.json` を確認。共有を有効にした組み合わせ以外にファイルを送らない。

## 合格条件
- 先に端末を通常操作できることを確認する。異常が出たら高FPSに上げず中断。
- 3回程度、両方の動画とiPhoneの座標が一つのフォルダに揃い、動画を再生できること。
- 両方に映る光の合図をできれば始めと終わりに入れ、それぞれの動画のコマ位置でズレとドリフトを測る。時計差は最小往復の時刻交換から推定した値で、映像の最初のコマや同期誤差そのものではない。Mac側は現状、骨格を記録しない。
- iPhone単体のMOV／座標は実記録で時刻が1 ms以内に一致した（30 FPS）。端末間やリリース時刻の精度に外挿しない。

## 録画の欠落と時刻合わせ

- 端末ごとに、実際に最初に保存したカメラのフレーム時刻をホスト時計へ変換して記録する。Macは `mac-timing.json`（macOS 15.2以降の録画コールバック）、iPhoneは `iphone-run.json` の `capture_timing`。候補時刻を確定できなければ、開始指示時刻やファイル作成時刻で代用しない。
- `sync-request.json` と、転送完了後に計測できた場合は `post-sync.json` で時計差を推定する。`python3 tools/check-lab-sync.py セッションフォルダ` はiPhoneの動画0秒に対応するMac動画上の推定位置を返す。両映像の同じ点灯位置を `--light-mac 秒 --light-phone 秒` で渡すと、補正残差を算出する。合わせ込めたと判断するには実映像の比較が必要。最初の再検証は同じカメラ・解像度・30 FPSで、両方に映る点灯・消灯を数回（うち一回は録画開始8秒以降）。各変化の直前・直後のフレーム時刻を `--light-event Mac直前 Mac直後 iPhone直前 iPhone直後`（秒、繰り返し指定可）で渡す。残差をフレーム幅つきで返す。前後の最短往復時間も記録があれば表示するが、残差区間に時計推定や露出の不確かさは含まれない。
- iPhoneは録画用エンコーダを開始予定前に準備し、動画と座標の書き込みをカメラ受信と別キューで行う。処理しきれない場合はキューを伸ばさず計数する。保存できたフレームにだけ骨格座標を紐づける。
- 不調時の見る順番: `max_capture_pts_gap_ms`／`max_capture_callback_gap_ms`（縦向きとして採用可能な入力）、`raw_callbacks`／`max_raw_callback_gap_ms`（アプリに届いた全映像コールバック）、`orientation_rejected_callbacks`（横向きで除外）、`writer_prepare_wall_ms`／`max_append_wall_ms`（書き込み処理時間）、`writer_queue_drops`／`writer_not_ready_drops`（書き込みが追いつかない）、`max_saved_pts_gap_ms`（ファイル上の欠落）。`camera_drop_reasons` はAVFoundationが返した理由の集計。ただし単独の指標だけで原因を断定しない。再生の時刻補正は欠けたコマを復元しない。
- `./tools/smoke-timing-mac.sh` で合成フレームによる実エンコード、動画と座標の時刻、7.3秒の意図的欠落の記録、時計換算を確認できる。別ケースでは連続する入力を送りながら書き込みキューを止め、入力側の欠落と区別できること、圧迫中の破棄数と骨格の対応を検証する。実機カメラは使用しない。

## 制約
ローカル検証用。Multipeer Connectivityの暗号化と、一時コードの相互チャレンジを使う。信頼できるネットワークでだけ使用する。本番向けのセキュリティ検証は未実施。このSDKではMultipeer Connectivity自体に非推奨警告が出るため、継続実装ではNetwork.frameworkへの移行を評価する。クラウド同期、自動バックグラウンド撮影、高フレームレートのライブ配信、同期プレーヤー、iPad実機は今回の対象外。
