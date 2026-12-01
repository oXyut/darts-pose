# Mac × iPhone 録画検証
このブランチは方式検証。単体版のアプリを上書きしないよう、このブランチのiPhone版は別アプリID（PoseTrack Lab）を使う。

1. Macで `./tools/build-mac-lab.sh` を実行し、`open DerivedData/PoseMacLab.app` で開く。Macアプリのカメラ許可を出してから「Macカメラを準備」。
2. 同じWi-Fiに置いたiPhoneに、このブランチのiOS版をXcodeのPersonal Teamで署名・Run。PoseTrack Labでカメラ開始。最初は30 FPS。Macで表示した一時コードを「Mac連携」に入力し、ローカルネットワークを許可。両端末を前面に置く。
3. Macで「3秒後に両方を録画」。iPhoneから準備済み応答が来た場合だけMacも開始。5秒ほどして「停止して回収」。どちらも最長30秒でローカル停止する。切断時はiPhone側の履歴に元データが残る。転送の自動再開は未実装。
4. Finderを開くボタンで、セッションごとの `mac.mov`、`iphone-video.mov`、`iphone-landmarks.ndjson`、`iphone-run.json`、`sync-request.json` を確認。共有を有効にした組み合わせ以外にファイルを送らない。

## 合格条件
- 先に端末を通常操作できることを確認する。異常が出たら高FPSに上げず中断。
- 3回程度、両方の動画とiPhoneの座標が一つのフォルダに揃い、動画を再生できること。
- 両方に映る光の合図をできれば始めと終わりに入れ、それぞれの動画のコマ位置でズレとドリフトを測る。時計差は最小往復の時刻交換から推定した値で、映像の最初のコマや同期誤差そのものではない。Mac側は現状、骨格を記録しない。
- iPhone単体のMOV／座標は実記録で時刻が1 ms以内に一致した（30 FPS）。端末間やリリース時刻の精度に外挿しない。

## 制約
ローカル検証用。Multipeer Connectivityの暗号化と、一時コードの相互チャレンジを使う。信頼できるネットワークでだけ使用する。本番向けのセキュリティ検証は未実施。このSDKではMultipeer Connectivity自体に非推奨警告が出るため、継続実装ではNetwork.frameworkへの移行を評価する。クラウド同期、自動バックグラウンド撮影、ライブ映像、同期プレーヤー、iPad実機は今回の対象外。
