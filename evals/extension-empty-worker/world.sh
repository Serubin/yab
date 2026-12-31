#!/bin/bash
# Runs run.py against a fresh throwaway world, and stops the app by the pid it started.
# usage: world.sh APP -- RUN_ARGS...
set -u
here=$(cd "$(dirname "$0")" && pwd)
app=${1:?usage: world.sh APP -- RUN_ARGS...}
shift
[ "${1:-}" = -- ] && shift
app=$(cd "$(dirname "$app")" && pwd)/$(basename "$app")
"$here/wait-idle.sh" || exit 1

# One world per repeat is run.py's own job: it calls this script once for each.
case " $* " in
  *" --scenario replaced-worker "*)
    case " $* " in *" --one "*) ;; *) exec python3 -I "$here/run.py" --app "$app" --world-script "$here/world.sh" "$@" ;; esac ;;
esac

exe="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$app/Contents/Info.plist")"
world="t409-$$"
domain="net.serubin.pane.test.$world"
scratch=$(mktemp -d)
defaults write "$domain" bench -bool true
defaults write "$domain" welcomed -bool true
vars=(HOME="$scratch" PATH=/usr/bin:/bin YAB_PROBE="$world" FAST_PROBE="$world")
[ -n "${YAB_TEST_NO_REPLACED_WORKER:-}" ] && vars+=(YAB_TEST_NO_REPLACED_WORKER="$YAB_TEST_NO_REPLACED_WORKER")
pid=

stop() {
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
    kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  fi
  defaults delete "$domain" 2>/dev/null
  rm -rf "$scratch" "$HOME/Library/Application Support/Pane ($world)"
}
trap stop EXIT
trap 'exit 130' INT TERM

env -i "${vars[@]}" "$exe" >/dev/null 2>"$scratch/app.log" &
pid=$!
sock="$HOME/Library/Application Support/Pane ($world)/bench.sock"
for _ in $(seq 1 240); do
  [ -S "$sock" ] && break
  kill -0 "$pid" 2>/dev/null || { echo "world.sh: the app exited before its bench socket appeared:" >&2; tail -5 "$scratch/app.log" >&2; exit 1; }
  sleep 0.5
done
T409_APP_PID=$pid python3 -I "$here/run.py" --world "$world" --app "$app" "$@"
status=$?
kill -0 "$pid" 2>/dev/null || { echo "world.sh: the app is gone; the end of its stderr:" >&2; tail -8 "$scratch/app.log" >&2; }
exit $status
