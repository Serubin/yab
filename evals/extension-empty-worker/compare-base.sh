#!/bin/bash
# Runs an existing scenario on origin/canary's build and on this one, and passes when this build fails nothing the base doesn't.
# usage: compare-base.sh early-close|idle-unload|failing-wakes RUNS   (T409_KEEP_BASE=1 keeps $TMPDIR/t409-base)
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
scenario=${1:?usage: compare-base.sh SCENARIO RUNS}
runs=${2:?usage: compare-base.sh SCENARIO RUNS}
base="${TMPDIR:-/tmp}/t409-base"
out=$(mktemp -d)

cleanup() {
  [ -n "${T409_KEEP_BASE:-}" ] || git -C "$root" worktree remove --force "$base" 2>/dev/null
  rm -rf "$out"
}
trap cleanup EXIT

"$here/wait-idle.sh" || exit 1
sha=$(git -C "$root" rev-parse origin/canary)
if ! { [ -d "$base" ] && [ "$(git -C "$base" rev-parse HEAD 2>/dev/null)" = "$sha" ] && [ -d "$base/build/Pane Dev.app" ]; }; then
  git -C "$root" worktree remove --force "$base" 2>/dev/null
  git -C "$root" worktree prune
  git -C "$root" worktree add --detach "$base" "$sha" >&2 || exit 1
  (cd "$base" && YAB_JOBS=2 ./build.sh >&2) || { echo '{"event":"compare","pass":false,"error":"the base did not build"}'; exit 1; }
fi

for build in base head; do
  app="$base/build/Pane Dev.app"
  [ "$build" = head ] && app="$root/build/Pane Dev.app"
  for n in $(seq 1 "$runs"); do
    "$here/world.sh" "$app" -- --scenario "$scenario" --repeat 3 >"$out/$build.$n" 2>&1
  done
done

python3 -I - "$scenario" "$out" <<'PY'
import glob, json, sys
scenario, out = sys.argv[1:]
result = {"event": "compare", "scenario": scenario}
failures, error = {}, None
for build in ("base", "head"):
    keys = set()
    for path in sorted(glob.glob(f"{out}/{build}.*")):
        summaries = []
        for line in open(path):
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("event") == "summary":
                summaries.append(d)
        if not summaries or not summaries[-1].get("pane_lines"):
            error = "no Pane log lines"
            continue
        keys.update(summaries[-1].get("failed_paths", []))
    failures[build] = sorted(keys)
result.update(head_failures=failures["head"], base_failures=failures["base"])
ok = error is None and set(failures["head"]) <= set(failures["base"])
if error:
    result["error"] = error
print(json.dumps({**result, "pass": ok}))
sys.exit(0 if ok else 1)
PY
