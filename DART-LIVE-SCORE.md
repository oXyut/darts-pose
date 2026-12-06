# Live DARTSLIVE score preview

In the Mac preflight or live board view, choose the two corners of the **total-score digits** (not the whole tablet screen). Leave a margin for all digits. The board map is separate. Move the camera or score screen only before re-selecting the region.

The preview reads locally from the existing camera feed. It bounds requests to one at a time and ignores temporary or missing readings; the most recently confirmed total is marked as such when reading is unavailable. It does not infer game results from the tip position, record throws automatically, or allocate a score jump to a throw. A skipped intermediate reading can combine multiple throws into one delta; a sole motion cue is not enough to prove the join. Keep that association provisional and require corroborating timing or throw-order evidence before logging it. A score-screen timestamp is not an impact timestamp.

Replay smoke test (images must already be cropped to the isolated score region; output frames can be exported locally at 5 fps):
```sh
xcrun swiftc -O MacLab/LiveScore.swift tools/smoke-live-score.swift -o /tmp/smoke-live-score
/tmp/smoke-live-score /path/to/local-cropped-frames/*.png
```

Without arguments the smoke executable checks stability, dropped observations, resets and large jumps. Do not commit recordings or crops.
