#!/usr/bin/env bash
# Synthetic fixtures only. Never invoke device-smoke.sh from this runner.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
for name in observation-archive observation-writer source-observation capture-outcomes capture-tap \
    capture-trace capture-trace-owner capture-trace-pump capture-trace-inspection \
    capture-trace-collection capture-trace-stream capture-trace-negotiation \
    board-measurement three-lab timing-mac diagnostics-build diagnostics-probe capture-readiness; do
    bash "tools/smoke-$name.sh"
done
