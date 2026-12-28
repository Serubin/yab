#!/bin/bash
# Waits until load1 < 3 and no swift-build runs, then exits 0; exits 1 after 30 minutes.
# usage: wait-idle.sh
deadline=$((SECONDS + 1800))
while :; do
  load=$(sysctl -n vm.loadavg | awk '{gsub(/[{}]/, ""); print $1}')
  busy=$(pgrep -x swift-build | wc -l | tr -d ' ')
  if awk -v l="$load" 'BEGIN { exit !(l < 3) }' && [ "$busy" = 0 ]; then
    exit 0
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "wait-idle: still busy after 30 minutes (load1 $load, $busy swift-build)" >&2
    exit 1
  fi
  sleep 10
done
