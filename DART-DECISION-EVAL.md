# 着弾候補の比較実験

- 合図ではなく、iPhone/iPadの手首の運動は「探す時間の範囲」を絞る用途。速度最大とリリースは別で、映像同期の実測誤差も別に扱う。
- 判定候補は、Macの盤面差分で増えた軸と黄緑フライトを分離して生成する。DARTSLIVE表示が読める場合は得点差を使い候補を絞るが、画像信号のない区画には点数だけで位置を置かない。
- モデル比較は「候補なし」を残し、同じ着弾前後の盤面切り抜きと候補A–DをJevとOpenAI Decisionsに与える。スコア画面を除き、候補の正解をモデルに知らせない。得点の絞り込みあり・なしを別に比較する。候補がそもそも生成されなければ、再ランキングでは復元できない。
- 12投（4ラウンド×3）は調整セットに混ぜない。記録項目は着弾時刻誤差、先端誤差mm、区画一致、未検出・誤検出、保留、1投ごとの遅延。正解位置は録画後に確認し、プレイ中の入力は不要。盤外・弾かれが含まれる場合は着弾なしの検出精度も別集計する。
- [Jev](https://www.getjevai.com/docs#images) と [OpenAI Decisions](https://developers.openai.com/api/docs/guides/decisions) を別々にテストする。 `tools/probe-decision-review.py` は既定でネットワーク送信なし。外部に画像を送る際は、盤面だけの切り抜きで被写体・背景・反射がないこと、費用を確認し、明示的に `--send` を付ける。APIキーは環境変数で渡し、コードや出力に含めない。

## Candidate-choice adapter for score regions and uncertain impacts

`tools/review-dart-vision.py` uses the public Jev and OpenAI Decisions choice schemas.
This is a standalone evaluation adapter. The separate native Mac trial uses OpenAI Decisions, not the Python process.

- Score-box: pass one reviewed, display-only annotated crop and up to four locally
  generated boxes `[left,top,right,bottom]` normalized to that crop. Ask which box
  contains only the cumulative digits. Verify stability with local OCR; do not
  let the service infer or overwrite the score.
- Impact: pass same-size reviewed board-only before/after PNG crops. Mark candidate
  points `[x,y]` on the second crop, normalized to its own pixels. Do not ask
  the service to invent coordinates when the local pipeline has no evidence.
- Candidate JSON maps one or more of `a`, `b`, `c`, `d` to normalized geometry.
  The adapter returns the original geometry, never model-generated coordinates.
  Abstention, a refusal, a foreign label, or uncalibrated/low confidence yields a
  hold. Even a high-confidence result is an unconfirmed proposal requiring local
  evidence and review.
- Defaults to no request. `--fixture FILE` evaluates a mock. Each explicit
  `--send` invokes exactly one provider once; there is no automatic retry. The
  runtime should batch hypotheses, prefer local OCR and motion as the default,
  and track budget per session on the order of 100 calls, not one per frame.
- If board landmarks move during dart removal, suspend localization. Recompute
  board and score regions only after the board is clear and stable over several
  frames; never adopt the hand/occluded frame as a clean reference.
- No recorded clip, camera full frame, or person image is necessary to verify the
  protocol. The two providers and two modes passed dry-run and fixture checks,
  including abstention, refusal, bad labels, low confidence and missing keys.
  Real quality, cost and latency are not measured by fixtures.

Example (dry run, using already-reviewed annotated crops):

```sh
python3 tools/review-dart-vision.py --provider openai --mode score-box \
  --candidates boxes.json display-annotated.png
python3 tools/review-dart-vision.py --provider jev --mode impact \
  --candidates tips.json before.png after-annotated.png
```

### Native Mac trial

- No key means no remote buttons and no requests. In Mac AI settings, use the
  masked field to save a project key in the macOS Keychain. No key is written to
  preferences or plain files. With permission the app reads the same entry after
  restarting. The Mac may ask for permission after an app-signature change; do
  not work around access control. The settings sheet can remove the saved key.
  Keep the key out of chat, code, Git and command arguments. Developer-only
  launches can also supply `POSETRACK_DECISIONS_API_KEY` privately.
- Before recording, the score-box helper asks if the existing crop contains all
  score digits, without ranking nearly identical boxes. A positive answer is
  accepted only if multiple local reads match the displayed local total. This
  check never moves the crop or changes DARTSLIVE scoring.
- After a local hold with candidate geometry, the impact helper can compare
  before/after stills and choose an existing point. Pixels outside the playing
  surface are masked. Reviewers should not invoke it if a hand or other person
  is visible inside the surface. With no viable local candidate, it stays on hold.
- The native trial sends only after clicking the relevant AI button, with at most
  one review of the same impact, no automatic retry, and a guard of 100 attempts
  per app launch. The existing local mode is independent.
- Authenticating, observing live provider quality and latency, and adapting to
  movement of the board are separate from the software-only tests.

## Native Mac Jev Box pilot

TypeSafe's native \`/v1/systemone\` (Jev 1.14, experimental image support) is separate from OpenAI Decisions and the older Jev adapter. Configure the TypeSafe key once in the Mac app's AI settings; it is persisted in a separate Keychain entry. The synthetic connection check does not send camera images.

- Score: preview the search bounds before sending that still crop; Jev proposes a box, Mac OCR checks the digits, and the user can accept the overlay or keep their existing crop. The scoreboard, not Jev or the geometry, supplies the displayed score.
- Impact: a score transition and independent camera motion must already agree. If local localization was inconclusive, an explicit action can send two board-masked stills. The returned box narrows an independent multi-frame local tip fit; the box center is never used as the impact. No local agreement means hold, not a fabricated tip. A credible local candidate needs no cloud call.
- No automatic requests/background upload. Do not send if a person/hand appears in the indicated image area. Score localisation and tip recovery need separate real-device validation.
