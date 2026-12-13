#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="$(mktemp -d)"
trap 'rm -rf -- "$out"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 -module-cache-path "$out/modules" \
  MacLab/ObservationArchive.swift MacLab/ObservationArchiveWriter.swift \
  tests/ObservationArchiveWriterSmoke.swift -o "$out/observation-writer-smoke"
"$out/observation-writer-smoke"
