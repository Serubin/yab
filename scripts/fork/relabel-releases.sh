#!/usr/bin/env bash
# Renames Pane releases whose labels ran ahead of their code to VERSION at their commit (T-203).
# usage: scripts/fork/relabel-releases.sh [dry-run|apply|verify [before|after|any]] [--repo OWNER/NAME]
set -euo pipefail

repo=Serubin/yab
mode=dry-run
expect=any
while [ $# -gt 0 ]; do
  case "$1" in
    dry-run|apply) mode="$1" ;;
    verify) mode=verify
            case "${2:-}" in before|after|any) expect="$2"; shift ;; esac ;;
    --repo) repo="${2:?--repo needs OWNER/NAME}"; shift ;;
    *) echo "usage: $0 [dry-run|apply|verify [before|after|any]] [--repo OWNER/NAME]" >&2; exit 2 ;;
  esac
  shift
done
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "relabel: bad repo $repo" >&2; exit 2; }
for tool in gh jq git; do command -v "$tool" > /dev/null || { echo "relabel: needs $tool" >&2; exit 2; }; done

# old tag, new tag, commit, build: the build line of each release's notes names the build it shipped.
RELABELS=(
  "v0.58.0-r1-webkit v0.47.19-r1-webkit 3c834968b09459e10bc71d0a70d9573b5c0aaa82 202612041024"
  "v0.58.0-r2-webkit v0.57.0-r2-webkit c8444344608e3c74d09e3c538be48da6fdefa4fe 202612050201"
  "v0.59.0-r1-webkit v0.57.0-r3-webkit c8444344608e3c74d09e3c538be48da6fdefa4fe 202612051102"
)
# Keeps its tag; its notes name v0.59.0-r1 as the release before it. The last field is its release ID.
NOTES_ONLY="v0.57.0-r1-webkit e070005831ae923c15f3a582459a7d1b628f8b89 202612060108 470858511"
LATEST=v0.57.0-r1-webkit

bodies="$(mktemp -d)"
trap 'rm -rf "$bodies"' EXIT

cat > "$bodies/v0.47.19-r1-webkit.md" <<'BODY'
### Upstream Yab

Upstream Yab 0.47.19, unchanged since Pane 0.56.1-r1.

- **Yab 0.47**: "User script managers, passkey autofill and extension side panels work on Chromium tabs as in Chrome, AppleScript reaches Yab with Chromium tabs open, and Yab comes back by itself after Update." (14 added, 113 fixed). [Read Yab 0.47 notes](https://yetanotherbrowser.com/changelog/0.47).

Based on Yab, by Serafim Korablev. Upstream notes: [yetanotherbrowser.com/changelog](https://yetanotherbrowser.com/changelog).

### Pane changes

- fix(extensions): Open popups in the window that was clicked ([#36](https://github.com/Serubin/yab/pull/36))
- feat(icon): Make Midnight the app bundle icon ([#38](https://github.com/Serubin/yab/pull/38))

Relabeled from Pane 0.58.0-r1 to match the upstream code it contains. The app itself still shows 0.58.0-r1 as its version.

Upstream Yab 0.47.19, build 202612041024. Built from `canary` at 3c834968b09459e10bc71d0a70d9573b5c0aaa82. Signed and notarized. WebKit only.
BODY

cat > "$bodies/v0.57.0-r2-webkit.md" <<'BODY'
### Upstream Yab

- **Yab 0.57**: "Tasks move to another plan when Claude is signed out" (3 fixed). [Read Yab 0.57 notes](https://yetanotherbrowser.com/changelog/0.57).
- **Yab 0.56**: "Chromium 158, with address bar, downloads and Gemini fixes" (1 added, 3 improved, 10 fixed). [Read Yab 0.56 notes](https://yetanotherbrowser.com/changelog/0.56).
- **Yab 0.55**: "Updates to pinned tabs, split views, and agent payments" (2 improved, 6 fixed). [Read Yab 0.55 notes](https://yetanotherbrowser.com/changelog/0.55).
- **Yab 0.54**: "A smoother day of browsing" (7 fixed). [Read Yab 0.54 notes](https://yetanotherbrowser.com/changelog/0.54).
- **Yab 0.53**: "Chromium pages no longer break with Error code 9 on a slow reload, Macs stop sending the same data back and forth, YNAB opens, and Bitwarden fills in Peek." (3 improved, 13 fixed). [Read Yab 0.53 notes](https://yetanotherbrowser.com/changelog/0.53).

Based on Yab, by Serafim Korablev. Upstream notes: [yetanotherbrowser.com/changelog](https://yetanotherbrowser.com/changelog).

Relabeled from Pane 0.58.0-r2 to match the upstream code it contains. The app itself still shows 0.58.0-r2 as its version.

Upstream Yab 0.57.0, build 202612050201. Built from `canary` at c8444344608e3c74d09e3c538be48da6fdefa4fe. Signed and notarized. WebKit only.
BODY

cat > "$bodies/v0.57.0-r3-webkit.md" <<'BODY'
### Upstream Yab

Upstream Yab 0.57.0, unchanged since Pane 0.57.0-r2.

- **Yab 0.57**: "Tasks move to another plan when Claude is signed out" (3 fixed). [Read Yab 0.57 notes](https://yetanotherbrowser.com/changelog/0.57).

Based on Yab, by Serafim Korablev. Upstream notes: [yetanotherbrowser.com/changelog](https://yetanotherbrowser.com/changelog).

Relabeled from Pane 0.59.0-r1 to match the upstream code it contains. The app itself still shows 0.59.0-r1 as its version.

Upstream Yab 0.57.0, build 202612051102. Built from `canary` at c8444344608e3c74d09e3c538be48da6fdefa4fe. Signed and notarized. WebKit only.
BODY

cat > "$bodies/v0.57.0-r1-webkit.md" <<'BODY'
### Upstream Yab

Upstream Yab 0.57.0, unchanged since Pane 0.57.0-r3.

- **Yab 0.57**: "Tasks move to another plan when Claude is signed out" (3 fixed). [Read Yab 0.57 notes](https://yetanotherbrowser.com/changelog/0.57).

Based on Yab, by Serafim Korablev. Upstream notes: [yetanotherbrowser.com/changelog](https://yetanotherbrowser.com/changelog).

### Pane changes

- fix(release): Version releases from VERSION, not the site ([#42](https://github.com/Serubin/yab/pull/42))

Upstream Yab 0.57.0, build 202612060108. Built from `canary` at e070005831ae923c15f3a582459a7d1b628f8b89. Signed and notarized. WebKit only.
BODY

api() { gh api -H 'X-GitHub-Api-Version: 2022-11-28' "$@"; }

# Sets GOT to the JSON at a GitHub API path, or to empty when it's a 404; any other failure stops the script.
get() {
  local out
  if out="$(api "$1" 2> /dev/null)"; then GOT="$out"; return; fi
  if jq -e '.status == "404"' <<<"$out" > /dev/null 2>&1; then GOT=""; return; fi
  echo "relabel: GET $1 failed: $out" >&2
  exit 1
}

# REF: "commit SHA" for a lightweight tag, "tag SHA" for an annotated one, empty when absent.
ref_of() {
  get "repos/$repo/git/ref/tags/$1"
  REF="$([ -z "$GOT" ] || jq -r '.object.type + " " + .object.sha' <<<"$GOT")"
}

# REL: the release whose tag is $1, empty when none.
release_of() {
  get "repos/$repo/releases/tags/$1"
  REL="$GOT"
}

build_of() {
  jq -r '.body' <<<"$1" | tr -d '\r' \
    | sed -nE 's/^Upstream Yab [0-9A-Za-z_.]+, build ([0-9]{12})\. Built from .*/\1/p' | tail -1
}

body_is() {
  [ "$(jq -r '.body' <<<"$1" | tr -d '\r')" = "$(cat "$bodies/$2.md")" ]
}

upstream_of() {
  local name="${1#v}"
  echo "${name%%-r*}"
}

title_of() {
  local name="${1#v}"
  echo "Pane ${name%-webkit} (WebKit only)"
}

fail=0
problem() { echo "relabel: $*" >&2; fail=1; }

# STATE: "before", "after" or "partial ..." for one rename, judged from GitHub, never from local tags.
state_of() {
  local old="$1" new="$2" sha="$3" build="$4" old_ref new_ref
  ref_of "$old"; old_ref="$REF"
  ref_of "$new"; new_ref="$REF"
  STATE="partial old=[${old_ref:-absent}] new=[${new_ref:-absent}]"
  # Anything but this rename's own steps means the tags moved since this script was written.
  if { [ -n "$old_ref" ] && [ "$old_ref" != "commit $sha" ]; } || { [ -n "$new_ref" ] && [ "$new_ref" != "commit $sha" ]; } \
     || { [ -z "$old_ref" ] && [ -z "$new_ref" ]; }; then
    STATE="conflict old=[${old_ref:-absent}] new=[${new_ref:-absent}]"
    problem "$old -> $new: the tags aren't where this rename left them; re-plan before applying"
    return
  fi
  if [ "$old_ref" = "commit $sha" ] && [ -z "$new_ref" ]; then
    release_of "$old"
    if [ -n "$REL" ] && [ "$(build_of "$REL")" = "$build" ] && [ "$(jq -r .name <<<"$REL")" = "$(title_of "$old")" ]; then
      STATE=before
    else
      problem "$old: no release of build $build titled $(title_of "$old")"
    fi
  elif [ -z "$old_ref" ] && [ "$new_ref" = "commit $sha" ]; then
    release_of "$new"
    if [ -n "$REL" ] && [ "$(jq -r .name <<<"$REL")" = "$(title_of "$new")" ] && body_is "$REL" "$new"; then
      STATE=after
    else
      problem "$new: its release isn't titled $(title_of "$new") with the planned notes"
    fi
  fi
}

notes_state() {
  local tag sha build id
  read -r tag sha build id <<<"$NOTES_ONLY"
  release_of "$tag"
  ref_of "$tag"
  if [ -z "$REL" ] || [ "$REF" != "commit $sha" ] || [ "$(build_of "$REL")" != "$build" ] \
     || [ "$(jq -r .id <<<"$REL")" != "$id" ]; then
    STATE="partial $tag isn't release $id of build $build at $sha"
    problem "$STATE"
  elif jq -r .body <<<"$REL" | grep -q 'unchanged since Pane 0\.59\.0-r1\.'; then
    STATE=before
  elif body_is "$REL" "$tag"; then
    STATE=after
  else
    STATE="partial $tag's notes are neither the old text nor the new"
    problem "$STATE"
  fi
}

running_releases() {
  get "repos/$repo/actions/workflows/release.yml/runs?per_page=20"
  RUNNING="$(jq '[.workflow_runs[] | select(.status != "completed")] | length' <<<"$GOT")"
}

check_local() {
  local old new sha build
  for line in "${RELABELS[@]}"; do
    read -r old new sha build <<<"$line"
    git cat-file -e "$sha^{commit}" 2> /dev/null || { problem "$sha isn't in this checkout; git fetch origin"; continue; }
    [ "$(git show "$sha:VERSION" | tr -d '[:space:]')" = "$(upstream_of "$new")" ] \
      || problem "VERSION at $sha isn't $(upstream_of "$new")"
  done
}

# Prints each release's state and sets OVERALL to before, after or partial.
report() {
  local old new sha build states=()
  for line in "${RELABELS[@]}"; do
    read -r old new sha build <<<"$line"
    state_of "$old" "$new" "$sha" "$build"
    echo "$old -> $new (${sha:0:7}, build $build): $STATE"
    states+=("${STATE%% *}")
  done
  notes_state
  echo "${NOTES_ONLY%% *} notes: $STATE"
  states+=("${STATE%% *}")
  get "repos/$repo/releases/latest"
  echo "latest release: $(jq -r .tag_name <<<"$GOT")"
  [ "$(jq -r .tag_name <<<"$GOT")" = "$LATEST" ] || problem "the latest release isn't $LATEST"
  case "$(printf '%s\n' "${states[@]}" | sort -u | tr '\n' ' ')" in
    "before ") OVERALL=before ;;
    "after ") OVERALL=after ;;
    *) OVERALL=partial ;;
  esac
  echo "state: $OVERALL"
}

run() {
  printf '+'; printf ' %q' "$@"; printf '\n'
  [ "$mode" = apply ] || return 0
  "$@"
}

relabel_one() {
  local old="$1" new="$2" sha="$3" id
  ref_of "$new"
  [ "$REF" = "commit $sha" ] \
    || run gh api -X POST "repos/$repo/git/refs" -f "ref=refs/tags/$new" -f "sha=$sha" --silent
  release_of "$old"
  [ -n "$REL" ] || release_of "$new"
  id="$(jq -r '.id // empty' <<<"$REL")"
  [ -n "$id" ] || { problem "no release under $old or $new"; return; }
  [ "$mode" != apply ] || printf '%s\n' "$REL" > "$backup/$old.json"
  run gh api -X PATCH "repos/$repo/releases/$id" -f "tag_name=$new" -f "name=$(title_of "$new")" \
    -F "body=@$bodies/$new.md" -f make_latest=false --silent
  if [ "$mode" = apply ]; then
    release_of "$new"
    [ "$(jq -r .id <<<"$REL")" = "$id" ] || { problem "release $id didn't move to $new; $old kept"; return; }
  fi
  ref_of "$old"
  [ -z "$REF" ] || run gh api -X DELETE "repos/$repo/git/refs/tags/$old" --silent
}

if [ "$mode" = verify ]; then
  report
  case "$expect" in
    any) [ "$OVERALL" != partial ] || problem "some releases are relabeled and some aren't" ;;
    *) [ "$OVERALL" = "$expect" ] || problem "expected state $expect, found $OVERALL" ;;
  esac
  exit "$fail"
fi

check_local
running_releases
[ "$RUNNING" = 0 ] || problem "a release run is queued or in progress; the tag it takes could race the rename"
report
[ "$fail" = 0 ] || exit 1
[ "$OVERALL" != after ] || { echo "relabel: nothing to do"; exit 0; }
[ "$OVERALL" = before ] || echo "relabel: some releases are already relabeled; apply finishes the rest" >&2

if [ "$mode" = apply ]; then
  backup="$(mktemp -d "${TMPDIR:-/tmp}/relabel-backup.XXXXXX")"
  echo "relabel: each release's name and notes are saved in $backup before it changes"
fi
for line in "${RELABELS[@]}"; do
  read -r old new sha build <<<"$line"
  [ "$mode" = apply ] || { echo "--- notes for $new"; cat "$bodies/$new.md"; }
  relabel_one "$old" "$new" "$sha"
done
read -r tag _ _ notes_id <<<"$NOTES_ONLY"
[ "$fail" = 0 ] || exit 1
[ "$mode" = apply ] || { echo "--- notes for $tag"; cat "$bodies/$tag.md"; }
release_of "$tag"
[ "$mode" != apply ] || printf '%s\n' "$REL" > "$backup/$tag.json"
run gh api -X PATCH "repos/$repo/releases/$notes_id" -F "body=@$bodies/$tag.md" --silent

if [ "$mode" = dry-run ]; then
  echo "relabel: dry run, nothing changed; run with apply to make these calls"
  exit "$fail"
fi
running_releases
[ "$RUNNING" = 0 ] || problem "a release run started during the rename; check the tag it takes"
report
[ "$OVERALL" = after ] || problem "finished in state $OVERALL"
echo "relabel: done; in each checkout run git fetch --prune --prune-tags origin"
exit "$fail"
