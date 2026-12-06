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

## Macで同期再生

「今回の録画を同期再生」、または「過去の録画を同期再生…」から記録フォルダを選ぶ。両方の最初の保存フレームを時計差で揃え、共通して映っている区間を左右に並べる。左右で再生・シークを共有し、先に始まった側の冒頭と、片方だけに残る末尾は再生しない。元ファイルは切り取らない。記録が不足する古いセッションは再生できない。補正後の精度や録画途中の欠落は、別途両映像を照合して検証する。

`./tools/smoke-sync-review.sh [セッションフォルダ]` はオフセットの両方向・共通区間なしを確認する。実録画のフォルダを渡した場合は、同じ再生用合成で両画面を描画する。描画確認には中心部が明るいセッションを使う。

## 録画の欠落と時刻合わせ

- 端末ごとに、実際に最初に保存したカメラのフレーム時刻をホスト時計へ変換して記録する。Macは `mac-timing.json`（macOS 15.2以降の録画コールバック）、iPhoneは `iphone-run.json` の `capture_timing`。候補時刻を確定できなければ、開始指示時刻やファイル作成時刻で代用しない。
- `sync-request.json` と、転送完了後に計測できた場合は `post-sync.json` で時計差を推定する。`python3 tools/check-lab-sync.py セッションフォルダ` はiPhoneの動画0秒に対応するMac動画上の推定位置を返す。両映像の同じ点灯位置を `--light-mac 秒 --light-phone 秒` で渡すと、補正残差を算出する。合わせ込めたと判断するには実映像の比較が必要。最初の再検証は同じカメラ・解像度・30 FPSで、両方に映る点灯・消灯を数回（うち一回は録画開始8秒以降）。各変化の直前・直後のフレーム時刻を `--light-event Mac直前 Mac直後 iPhone直前 iPhone直後`（秒、繰り返し指定可）で渡す。残差をフレーム幅つきで返す。前後の最短往復時間も記録があれば表示するが、残差区間に時計推定や露出の不確かさは含まれない。
- iPhoneは録画用エンコーダを開始予定前に準備し、動画と座標の書き込みをカメラ受信と別キューで行う。処理しきれない場合はキューを伸ばさず計数する。保存できたフレームにだけ骨格座標を紐づける。
- 不調時の見る順番: `max_capture_pts_gap_ms`／`max_capture_callback_gap_ms`（縦向きとして採用可能な入力）、`raw_callbacks`／`max_raw_callback_gap_ms`（アプリに届いた全映像コールバック）、`orientation_rejected_callbacks`（横向きで除外）、`writer_prepare_wall_ms`／`max_append_wall_ms`（書き込み処理時間）、`writer_queue_drops`／`writer_not_ready_drops`（書き込みが追いつかない）、`max_saved_pts_gap_ms`（ファイル上の欠落）。`camera_drop_reasons` はAVFoundationが返した理由の集計。ただし単独の指標だけで原因を断定しない。再生の時刻補正は欠けたコマを復元しない。
- `./tools/smoke-timing-mac.sh` で合成フレームによる実エンコード、動画と座標の時刻、7.3秒の意図的欠落の記録、時計換算を確認できる。別ケースでは連続する入力を送りながら書き込みキューを止め、入力側の欠落と区別できること、圧迫中の破棄数と骨格の対応を検証する。実機カメラは使用しない。

## 制約
ローカル検証用。Multipeer Connectivityの暗号化と、一時コードの相互チャレンジを使う。信頼できるネットワークでだけ使用する。本番向けのセキュリティ検証は未実施。このSDKではMultipeer Connectivity自体に非推奨警告が出るため、継続実装ではNetwork.frameworkへの移行を評価する。クラウド同期、自動バックグラウンド撮影、高フレームレートのライブ配信、iPad実機は今回の対象外。

## 3視点 Lab（Issue #13）

Macの「3台収録」ウインドウでUSB Webカメラを選んで準備。iPhoneとiPadにはXcodeから **PoseTrack 3台 Lab** を入れ、各端末で「カメラ開始 → Mac連携 → 対応する接続コード」を入力する。既存のiPhoneアプリとは別IDで、従来の2台用Macウインドウも残す。同じカメラを使う古いウインドウは先に閉じる。初回は撮影30 FPS・短い試験とし、構図共有は端末ごとに選ぶ。

Macは2台それぞれの時計差を推定する。2台から準備応答と開始指示の確認が揃った場合だけMacが録画する。通信切断時にすべての録画開始を原子的に取り消せるとは限らないので、端末上の記録も確認する。収録は最大30秒。停止後、Macの書類内の PoseTrack-Lab-3 に、Mac映像と端末ごとのMOV・骨格NDJSON・メタデータを回収する。自動再転送はない。時計差と最初の保存フレームの時刻から、次でタイムラインの起点を推定できる。

    python3 tools/check-three-sync.py <収録フォルダ>

試験前に `./tools/smoke-three-lab.sh` で、偽のセッションID、片端末のみの準備、期限切れ、重複ファイルと独立した時計差を確認できる。

**実機確認は別扱い。** iPad AirではDARTSLIVE Homeを可視ウインドウにし、検証アプリも表示したままにする。Mac連携画面のマルチタスク撮影表示を確認し、採点画面を操作してもiPadからのフレームと加点が進むかを確認する。完全バックグラウンド撮影は非対応。動画・骨格は収録後に転送する方式で、配信は録画前の構図確認のみ。ライブ姿勢解析・盤面座標・採点画面OCR・同期精度は今後の検証。採点アプリを全画面にする必要がある場合、まずMac盤面＋iPhoneフォームで試し、iPadを採点専用にする。

### Remembered devices in the three-camera lab

Register each slot once using the temporary code shown on the Mac. The role is checked before either side accepts recording commands. The enrollment derives a separate random-strength key per slot; subsequent connections prove possession of that key. Keys remain local in Keychain, are never written to run data, and are not sent to discoverable peers. A registered device reconnects while the app is visible; it does not enable the camera, start recording or share its preview automatically. Remove an old registration explicitly before enrolling a replacement. Two-device legacy discovery remains available with the legacy code flow.
### 盤面計測・投球とラウンド（Issue #14）

Macで盤面カメラを準備し **盤面計測… → 盤面カメラのライブ映像**。撮影位置を固定し、採点エリアのダブル外周を上（20）→右（6）→下（3）→左（11）の順で、それぞれ区画の真ん中をクリックする。中央のブルを別の検算点として指定し、次いでブルから6に向かう右方向の5境界（インブル外周、アウターブル外周、トリプル内外、ダブル内側）を指定する。左画面は推定外周・中心、右画面はホモグラフィで正面に直した映像とリング。拡大中はドラッグで移動できる。既定の採点面外径393.7 mmは15.5インチの公称値（DARTSLIVE Home）。採点面の同じ外径を実測して入力するとスケールの仮定を減らせる。カメラやボードが動いたら同じ補正を使わない。

**変化の比較元を保存**で、盤面の差分を黄で表示する。黄はダーツの刺さった先端ではなく映像の変化の候補。盤面に刺さる先端を左画面上でクリックすると、ピンクのマーカー・Count-Up推定点・ブルから何mmかがその場に出る。境界に近い場合の点は保留。盤外・不明は別ボタンで投順を残す。画面に出た実得点は任意の手入力で、補正映像の推定点と独立して保存する。候補を自動採点として確定することはない。

動画の場合は実フレームを前後して着弾時刻と先端が見えたフレームを別々に指定できる。ライブの時刻はMacの映像時刻。3台収録の回収後に **回収した姿勢を照合**を押すと、各端末の開始フレームと時計差を使い、着弾前450msの姿勢候補を添える。不明な時刻や補正できない端末は推測しない。リリースの瞬間や三次元復元ではない。スコアOCRと自動先端確定はまだない。盤面動画単体を開いても距離と推定点・投順の記録は可能。

**JSONを書き出す…** で1投ごとの位置・距離・得点・時刻・姿勢候補とラウンド集計をMac内に保存する。未確定投があるラウンドは推定合計を空にし、点が取れた投だけの小計を別に保持する。合成テストは `./tools/smoke-board-measurement.sh [ローカル盤面動画]`。実機の先端誤差、採点との一致率、ライブ遅延は、今後の検証で別々に測る。

### 録画前補正

盤面カメラを準備すると補正画面が開く。Mac内の登録済み盤面だけを、画像の特徴から照合する。ダーツを抜いた状態で、撮影映像の外周とブル、補正画像のリングを見て「補正を確定」。合わないときは位置を戻して「再検出」。カメラを選び直す／準備し直すと解除される。補正は収録ごとの three-sync-request.json（schema_version 2）に保存する。別の盤面・大きな画角変更では、安全のため提案できないことがある。基準画像（盤面だけを切り抜いたPNG）と補正用のJSONはApp SupportのPoseTrack/BoardReferenceに置き、Gitには含めない。録画フォルダや写真ライブラリはスキャンしない。

### 録画中の解析（試作）

補正済みで録画すると盤面計測画面に移る。録画中だけ、両端末から肩・肘・手首6点を最大およそ8 HzでMacに送る。映像のライブ転送は行わず、録画ファイルは従来どおり停止後に回収する。変化候補の時刻または手動で選んだ時刻を使い、投球の先端をクリックして「着弾を登録」。その場で区画・ブルからの概算距離・手首の見切れ等を確認できる。投球フォーム自体の優劣、リリース時刻、自動先端確定と得点OCRは別途検証が必要。受信した姿勢が不足した場合、補間で助言を作らない。
