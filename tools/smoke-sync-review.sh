#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library MacLab/SyncReview.swift tests/SyncReviewSmoke.swift -o "$tmp/sync-review"
"$tmp/sync-review" "$@"
