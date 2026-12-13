#!/usr/bin/env bash
# In-memory synthetic frames, using the Swift interpreter without signing a test executable.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
for source in MacLab/LiveScore.swift MacLab/CountUpCore.swift \
    MacLab/CountUpScoreOCR.swift MacLab/CountUpLiveScoreAdapter.swift; do
    cat "$source" >> "$out/fixture.swift"
    printf '\n' >> "$out/fixture.swift"
done
sed -E 's/^@main[[:space:]]*//' tests/CountUpLiveScoreAdapterSmoke.swift >> "$out/fixture.swift"
printf '\nCountUpLiveScoreAdapterSmoke.main()\n' >> "$out/fixture.swift"
xcrun swift -O -swift-version 5 "$out/fixture.swift"
