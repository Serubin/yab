#!/bin/bash
# Builds Yab, then runs the check's four parts side by side: the longest,
# a yes after five minutes, sets the time.
set -euo pipefail
cd "$(dirname "$0")/../.."
[ -n "${YAB_BIN:-}" ] || ./build.sh
out=${YAB_FARM_OUT:-work/agent-needs-user}
mkdir -p "$out"
pids=()
for part in codex claude own cli; do
    python3 evals/agent-needs-user/check.py ${YAB_BIN:+--bin "$YAB_BIN"} --out "$out" --only "$part" > "$out/$part.txt" 2>&1 &
    pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
cat "$out"/*.txt
exit $failed
