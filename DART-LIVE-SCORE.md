# Live DARTSLIVE score preview

In the Mac preflight or live board view, choose the two corners of the **total-score digits** (not the whole tablet screen). Leave a margin for all digits. The board map is separate. Move the camera or score screen only before re-selecting the region.

The preview reads locally from the existing camera feed. It bounds requests to one at a time and ignores temporary or missing readings; the most recently confirmed total is marked as such when reading is unavailable. It does not infer game results from the tip position, record throws automatically, or allocate a score jump to a throw. The experimental purple marker is a spatial proposal only. A skipped intermediate reading can combine multiple throws into one delta; a sole motion cue is not enough to prove the join. Keep that association provisional and require corroborating timing or throw-order evidence before logging it. A score-screen timestamp is not an impact timestamp.

Replay smoke test (images must already be cropped to the isolated score region; output frames can be exported locally at 5 fps):
```sh
xcrun swiftc -O MacLab/LiveScore.swift tools/smoke-live-score.swift -o /tmp/smoke-live-score
/tmp/smoke-live-score /path/to/local-cropped-frames/*.png
```

Without arguments the smoke executable checks stability, dropped observations, resets and large jumps. Do not commit recordings or crops.

## Experimental live impact preview

Use the empty-board preflight, keep the DARTSLIVE digit region visible, and leave the board preview open while recording. The app processes a separate board crop at camera cadence, without accelerating the existing UI preview. It checks an independent persistent motion cue and several before/after windows. It withholds the location when there is too little video evidence, nearby score updates, or disagreeing positions. Confirming the preflight uses the five latest empty-board frames if available.

The purple marker, distance and timing window are not recorded as a confirmed throw or used to override DARTSLIVE. Do not assume two display updates imply two valid pose associations. The board position is approximate; review the crop and cross-check from multiple sessions before treating it as a measurement. The positional estimator requires roughly 24–30 fps of board frames and remains experimental. No cloud model or network dependency.

```sh
xcrun swiftc -O MacLab/BoardMeasurement.swift MacLab/LiveImpact.swift tools/smoke-live-impact.swift -o /tmp/smoke-live-impact
/tmp/smoke-live-impact /path/to/local/session 30 SCORE_CHANGE_SECONDS...
```
