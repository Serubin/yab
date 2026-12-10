#!/bin/bash
# Assembles the GitHub Pages site for Pane's update feeds and What's New page from one release's files.
# usage: SITE=URL FEEDS="flavor:dir ..." scripts/fork/assemble-feed.sh BUILT_DIR WHATS_NEW_DIR OUT_DIR
set -euo pipefail

built="$1" whats_new="$2" out="$3"
: "${SITE:?}" "${FEEDS:?}"
bust="${GITHUB_RUN_ID:-$$}"
here="$(cd "$(dirname "$0")" && pwd)"

shipped=0
# A Pages deploy replaces the whole site, so a feed this release didn't ship keeps its live copy.
# shellcheck disable=SC2086 # FEEDS is flavor:dir pairs; the root and webkit/ feeds are Yab-era, carried over
for pair in $FEEDS -:. -:webkit; do
  flavor="${pair%%:*}" dir="${pair#*:}"
  mkdir -p "$out/$dir"
  if [ -f "$built/feed-$flavor/appcast.json" ]; then
    cp "$built/feed-$flavor/appcast.json" "$out/$dir/appcast.json"
    shipped=$((shipped + 1))
    continue
  fi
  live="$SITE/${dir#.}"; live="${live%/}/appcast.json"
  code="$(curl -sS --retry 3 -H 'Cache-Control: no-cache' -o "$out/$dir/appcast.json" \
    -w '%{http_code}' "$live?run=$bust")"
  case "$code" in
    200) python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$out/$dir/appcast.json" ;;
    404) rm -f "$out/$dir/appcast.json"; echo "no feed at $live yet" ;;
    *) echo "::error::$live answered $code; not deploying a site without it"; exit 1 ;;
  esac
done
if [ "$shipped" -gt 0 ]; then
  # Same rule as the feeds: this release's entry joins the live page's, so history survives the deploy.
  live="$SITE/pane/whats-new/entries.json"
  live_copy="$(mktemp)"
  args=()
  code="$(curl -sS --retry 3 -H 'Cache-Control: no-cache' -o "$live_copy" \
    -w '%{http_code}' "$live?run=$bust")"
  case "$code" in
    200) args=(--live "$live_copy") ;;
    404) echo "no What's New page at $live yet" ;;
    *) echo "::error::$live answered $code; not deploying a site without it"; exit 1 ;;
  esac
  python3 -I "$here/whats-new.py" page --entry "$whats_new/entry.json" --site "$SITE" \
    --seed "$here/whats-new-seed.json" --relabel "$here/whats-new-relabel.json" \
    --out "$out/pane/whats-new" "${args[@]}"
fi
[ -z "${GITHUB_OUTPUT:-}" ] || echo "shipped=$shipped" >> "$GITHUB_OUTPUT"
find "$out" -type f
[ "$shipped" -gt 0 ] || echo "::warning::no flavor shipped; the feeds stay as they are"
