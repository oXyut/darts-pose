#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 -module-cache-path "$out/modules" \
  MacLab/ObservationArchive.swift MacLab/ObservationArchiveWriter.swift \
  MacLab/SourceObservationBatch.swift tests/SourceObservationBatchSmoke.swift \
  -o "$out/source-observation-smoke"
"$out/source-observation-smoke"
