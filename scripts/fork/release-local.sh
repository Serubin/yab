#!/bin/bash
# Cuts a signed, notarized canary release of Pane on this Mac, as release.yml would, then has feed.yml publish its feeds.
# usage: scripts/fork/release-local.sh [--engines all|webkit] [--dry-run] [--cancel-ci] [--keep] [--yes]
set -euo pipefail

engines=all cancel_ci=0 keep=0 yes=0 dry_run=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --engines) engines="$2"; shift 2 ;;
    --cancel-ci) cancel_ci=1; shift ;;
    --keep) keep=1; shift ;;
    --yes) yes=1; shift ;;
    -h|--help) sed -n '2,3p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

REPO="${PANE_REPO:-Serubin/yab}"
die() { echo "release-local: $*" >&2; exit 1; }
say() { printf '\n==> %s\n' "$*"; }
ask() { local answer; read -r -p "$1 [y/N] " answer || answer=; [ "$answer" = y ] || [ "$answer" = Y ]; }

say "Preflight"
[ "$(uname -s)" = Darwin ] || die "needs macOS"
gh auth status -h github.com >/dev/null 2>&1 || die "gh isn't signed in"
# CI has neither; either would change what ships.
for f in "$HOME/.config/yab/google-client.env" "$HOME/.config/yab-release/profile.env"; do
  [ ! -e "$f" ] || die "$f would be built into the release; move it aside first"
done
if [ -n "${YAB_XCODE:-}" ]; then
  test -d "$YAB_XCODE/Contents/Developer" || die "no Xcode at $YAB_XCODE"
  export DEVELOPER_DIR="$YAB_XCODE/Contents/Developer"
fi
xcodebuild -version | sed -n 1p
# dmgbuild 1.6.7 needs 3.10; macOS's own /usr/bin/python3 is older.
python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' || die "python3 on PATH is $(python3 --version); dmgbuild needs 3.10+"
if [ -z "${YAB_SIGN_IDENTITY:-}" ]; then
  # By hash: a renewed certificate shares its name with the old one, which codesign calls ambiguous.
  hashes="$(security find-identity -v -p codesigning | awk '/"Developer ID Application: /{print $2}' | sort -u)"
  [ "$(grep -c . <<<"$hashes")" = 1 ] \
    || die "expected one Developer ID Application identity, found $(grep -c . <<<"$hashes"); set YAB_SIGN_IDENTITY to its SHA-1"
  YAB_SIGN_IDENTITY="$hashes"
fi
security find-identity -v -p codesigning | grep -F "$YAB_SIGN_IDENTITY" || die "no identity $YAB_SIGN_IDENTITY"
notary_profile="${YAB_NOTARY_PROFILE:-yab}"
if ! xcrun notarytool history --keychain-profile "$notary_profile" >/dev/null; then
  hint="notarytool profile '$notary_profile' doesn't work: xcrun notarytool store-credentials $notary_profile"
  [ "$dry_run" = 1 ] && echo "warning: $hint" >&2 || die "$hint"
fi
# notarytool can't read its profile once the screen locks, and an idle display locks it.
caffeinate -di -w $$ &

# A pending canary release.yml run may hold the version this one takes.
settle_ci() {
  local runs
  runs="$(gh run list -R "$REPO" --workflow release.yml --branch canary --limit 20 --json databaseId,status,createdAt \
    --jq '.[] | select(.status != "completed") | "\(.databaseId) \(.status) \(.createdAt)"')"
  [ -n "$runs" ] || return 0
  echo "release.yml runs on canary not finished:"; echo "$runs"
  [ "$cancel_ci" = 1 ] || ask "Cancel them?" || die "a pending release.yml run would collide; let it finish or cancel it"
  while read -r id _; do gh run cancel "$id" -R "$REPO" </dev/null; done <<<"$runs"
}
settle_ci

work="$(mktemp -d "${TMPDIR:-/tmp}/pane-release.XXXXXX")"
published=0
cleanup() {
  cd /
  if [ "$keep" = 1 ] || { [ "$published" = 0 ] && [ -d "$work/out" ]; }; then
    echo "kept $work"
  else
    rm -rf "$work"
  fi
}
trap cleanup EXIT

say "Source"
# A clone, not a worktree, so tags are exactly GitHub's; objects are borrowed from this checkout.
objects="$(git -C "$(dirname "$0")" rev-parse --path-format=absolute --git-common-dir)"
src="$work/src"
git clone --quiet --reference "$objects" --branch canary "https://github.com/$REPO.git" "$src"
cd "$src"
sha="$(git rev-parse HEAD)"
echo "canary is $sha"
yml_env() { sed -n "s/^  $1: //p" .github/workflows/release.yml; }
BUNDLE_ID="$(yml_env PANE_BUNDLE_ID)" LATEST_FLAVOR="$(yml_env LATEST_FLAVOR)" CEF_SHA1="$(yml_env CEF_SHA1)"
[ -n "$BUNDLE_ID" ] && [ -n "$LATEST_FLAVOR" ] && [ -n "$CEF_SHA1" ] || die "can't read release.yml's env"

say "Version"
plan="$(python3 -I scripts/fork/release-plan.py matrix --engines "$engines" --latest "$LATEST_FLAVOR")"
upstream="$(python3 -I scripts/fork/upstream-version.py)"
build="$(date -u +%Y%m%d%H%M)"
gh api --paginate "repos/$REPO/git/matching-refs/tags/v$upstream-r" --jq '.[]' | jq -s . > "$work/refs.json"
version="$(python3 -I scripts/fork/release-plan.py revision --refs "$work/refs.json" --upstream "$upstream" \
  --engines "$engines" --sha "$sha")"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*(-[A-Za-z0-9.]+)?$ ]] || die "version $version isn't one build.sh accepts"
owner="$(tr '[:upper:]' '[:lower:]' <<<"${REPO%%/*}")"
site="https://$owner.github.io/${REPO#*/}"
flavors=()
while IFS= read -r f; do flavors+=("$f"); done < <(jq -r '.matrix.include[].flavor' <<<"$plan")
echo "Pane $version (upstream $upstream), build $build, flavors ${flavors[*]}"
plan_of() { jq -r --arg f "$1" --arg k "$2" '.matrix.include[] | select(.flavor == $f) | .[$k]' <<<"$plan"; }

python3 -I scripts/fork/whats-new.py notes --version "$version" --upstream "$upstream" \
  --head "$sha" --repo "$REPO" --site "$site" \
  --date "${build:0:4}-${build:4:2}-${build:6:2}" --build "$build" --out "$work/whats-new"

[ "$dry_run" = 0 ] || { cat "$work/whats-new/notes.md"; say "Dry run: stopping before the build"; exit 0; }

say "dmgbuild, pinned by hash"
cat > "$work/dmgbuild.txt" <<'REQ'
dmgbuild==1.6.7 --hash=sha256:37ee5771c377beb3203d9164aae8046ffed8531c06edf9227f5788b3c599b1bf
ds-store==1.3.3 --hash=sha256:b92a371efbf1b4ccce2a04d1ed13fceacc4736c81ba09cf5aefb74c088160a35
mac-alias==2.2.3 --hash=sha256:7362b521d2132ef92f606a37abfed5fcd849ceb2f28b6f9743e014b02af92f0d
REQ
python3 -m venv .build/dmgbuild
.build/dmgbuild/bin/pip install --quiet --require-hashes --only-binary :all: --no-deps -r "$work/dmgbuild.txt"

# Only what release.yml gives build.sh: any other YAB_* from this shell would change the build.
clean_env=(env -i "PATH=$PATH" "HOME=$HOME" "USER=$USER" "LOGNAME=${LOGNAME:-$USER}" "TMPDIR=${TMPDIR:-/tmp}"
  "LANG=${LANG:-en_US.UTF-8}" "TERM=${TERM:-dumb}" ${DEVELOPER_DIR:+"DEVELOPER_DIR=$DEVELOPER_DIR"})

for flavor in "${flavors[@]}"; do
  tag="v$version$(plan_of "$flavor" suffix)"
  download_url="$site/$(plan_of "$flavor" feed_dir)"
  say "Build $flavor ($tag)"
  build_env=("${clean_env[@]}" "YAB_VERSION=$version" "YAB_BUILD_NUMBER=$build" "YAB_DOWNLOAD_URL=$download_url"
    "YAB_CHANGELOG_URL=$site/pane/whats-new/#v$version" "YAB_UNIVERSAL=0"
    "YAB_SIGN_IDENTITY=$YAB_SIGN_IDENTITY" "YAB_NOTARY_PROFILE=$notary_profile")
  if [ "$flavor" = chromium ]; then
    cef="$("${clean_env[@]}" bash scripts/cef/fetch.sh)"
    grep -q "^$CEF_SHA1 " "$cef/.verified" || die "CEF archive isn't the pinned $CEF_SHA1"
    helper_app="$("${clean_env[@]}" bash YabCore/build.sh | tail -1)"
    test -x "$helper_app/Contents/MacOS/PaneCore" || die "no PaneCore at $helper_app"
    build_env+=("YAB_CEF=1" "YAB_CEF_DIR=$cef" "YAB_CEF_HELPER=$helper_app/Contents/MacOS/PaneCore")
  else
    build_env+=("YAB_CEF=0")
  fi
  "${build_env[@]}" ./build.sh release ship

  say "Check $flavor"
  app="build/Pane.app"
  plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
  [ "$(plist CFBundleIdentifier)" = "$BUNDLE_ID" ] || die "bundle id is $(plist CFBundleIdentifier)"
  [ "$(plist CFBundleVersion)" = "$build" ] || die "build is $(plist CFBundleVersion)"
  [ "$(plist CFBundleShortVersionString)" = "$version" ] || die "version is $(plist CFBundleShortVersionString)"
  cef="$app/Contents/Frameworks/Chromium Embedded Framework.framework"
  if [ "$flavor" = chromium ]; then
    test -x "$app/Contents/MacOS/PaneCore" && test -d "$cef" || die "a Chromium build without Chromium"
  else
    [ ! -e "$app/Contents/MacOS/PaneCore" ] && [ ! -e "$cef" ] || die "a WebKit-only build carries Chromium"
  fi
  [ "$(plist YabFeed)" = "${download_url%/}/appcast.json" ] || die "YabFeed is $(plist YabFeed)"
  ! plist YabDebug >/dev/null 2>&1 || die "a debug build"
  [ "$(lipo -archs "$app/Contents/MacOS/pane")" = arm64 ] || die "pane isn't arm64 only"
  codesign --verify --deep --strict "$app"
  spctl --assess --type execute -vv "$app"
  xcrun stapler validate "$app"
  xcrun stapler validate build/pane.dmg
  spctl --assess --type open --context context:primary-signature -vv build/pane.dmg

  /usr/bin/python3 -I - build/appcast.json "https://github.com/$REPO/releases/download/$tag" <<'PY'
import json, sys
path, base = sys.argv[1], sys.argv[2]
cast = json.load(open(path))
cast['url'] = base + '/pane.zip'
cast['dmg'] = base + '/pane.dmg'
json.dump(cast, open(path, 'w'), indent=2)
PY
  out="$work/out/$flavor"
  mkdir -p "$out"
  [ ! -d build/Pane.app.dSYM ] || ditto -c -k --keepParent build/Pane.app.dSYM "$out/Pane.app.dSYM.zip"
  cp build/pane.dmg build/pane.zip build/appcast.json "$out/"
  cp "$work/whats-new/entry.json" "$out/whats-new.json"
done

say "Publish"
cat "$work/whats-new/notes.md"
echo
for flavor in "${flavors[@]}"; do
  echo "  v$version$(plan_of "$flavor" suffix) at $sha: $(cd "$work/out/$flavor" && echo *)"
done
[ "$yes" = 1 ] || ask "Create these GitHub releases on $REPO and publish their feeds?" \
  || die "not published; the build is in $work/out"
# The hourly sync may have dispatched a run during the build.
settle_ci
for flavor in "${flavors[@]}"; do
  tag="v$version$(plan_of "$flavor" suffix)"
  channel=(--latest=false)
  [ "$flavor" != "$LATEST_FLAVOR" ] || channel=(--latest)
  title="Pane $version" engines_note="Chromium tabs use stock CEF."
  [ "$flavor" != webkit ] || { title="Pane $version (WebKit only)"; engines_note="WebKit only."; }
  # whats-new.py's BUILD_LINE parses this sentence; keep it as release.yml writes it.
  {
    cat "$work/whats-new/notes.md"
    printf '\nUpstream Yab %s, build %s. Built from `canary` at %s. Signed and notarized. %s Built outside CI.\n' \
      "$upstream" "$build" "$sha" "$engines_note"
  } > "$work/notes-$flavor.md"
  gh release create "$tag" --repo "$REPO" --target "$sha" "${channel[@]}" \
    --title "$title" --notes-file "$work/notes-$flavor.md" "$work/out/$flavor"/*
done
published=1

if gh workflow run feed.yml -R "$REPO" --ref canary -f version="$version"; then
  say "Released $version; feed.yml is publishing the feeds: gh run list -R $REPO --workflow feed.yml"
else
  die "released $version, but feed.yml didn't start; rerun: gh workflow run feed.yml -R $REPO --ref canary -f version=$version"
fi
