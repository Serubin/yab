# Working on Yab

Rules for everyone who changes Yab, people and coding agents alike.
CONTRIBUTING.md covers how to send a change; this file covers how to make one.

## This checkout is a fork

This repo is Serubin/yab, a personal fork of yetanotherbrowser/yab. Upstream's
contribution process does not apply here. Ignore:

- opening or finding an issue before a change, and commenting to take one;
- a maintainer's yes on a picture before a visible change (the "Writing"
  rule below and CONTRIBUTING.md's "Making a change" steps 1, 4 and 7);
- the pull request template, and mentioning known test failures in a PR;
- upstream's commit subject style. Commits use the `/commit` skill's format.

Pull requests go inside the fork (`--repo Serubin/yab --base canary`), never
against upstream. The build, test, proof, design-system, command-field and
settings rules still apply. `canary` is the fork; `main` is an exact mirror
of upstream's `main` that the sync fast-forwards. Never commit to `main` or
open a pull request into it yourself; the only pull requests into `main` are
the sync's own `upstream-sync` ones, described below. `canary` takes changes
only through pull requests, with signed commits: never push to it.

The fork ships as Pane. Releases (`.github/workflows/release.yml`) build
WebKit only (`RELEASED` in `scripts/fork/release-plan.py`); Chromium's
definitions stay but nothing builds it. `pane/webkit/` on GitHub Pages is
WebKit's own feed, and `pane/` serves the same WebKit build so installs of
the old Chromium flavor move to it. The root and `webkit/` feeds serve the
fork's earlier Yab-named builds and are only carried over. Each canary
release also adds its entry to `pane/whats-new/` on Pages
(`scripts/fork/whats-new.py`, tested by
`python3 -I scripts/fork/test_whats_new.py`); it links to upstream's notes
instead of copying them; `scripts/fork/whats-new-seed.json` holds the earlier
releases it adds when missing, made by `whats-new.py backfill`;
`scripts/fork/whats-new-relabel.json` retires and replaces the entries of
relabeled releases (`page --relabel`). A release
is versioned as the released commit's upstream version plus a fork revision,
`0.50.2-r3`. That version is the higher of the commit's `VERSION` and the
newest version in its `scripts/fork/upstream-versions.txt` whose upstream
commit it contains (`scripts/fork/upstream-version.py` computes it, tested by
`python3 -I scripts/fork/test_upstream_version.py`), so a release names the
upstream code it contains. Each line of that file is `X.Y.Z <full sha>`: the
commit that bumped `VERSION` to X.Y.Z, else upstream `main`'s tip three hours
after the build stamp on upstream's changelog page. The revision restarts at
r1 when the version changes. Don't edit `VERSION` or the map by hand, except
to add a line the sync refused as too far above the last one.
`sync-upstream.yml` syncs upstream on the hour and, at half past, starts a
release of the WebKit flavor of `canary` when its upstream version is newer
than its newest release's, or it has fork commits since that release
that touch more than Markdown, `docs/` or `.github/`
(`scripts/fork/release-plan.py`, tested by
`python3 -I scripts/fork/test_release_plan.py`). It also reruns a release's
failed feed deploy, up to three attempts.

The hourly sync also appends new versions to `canary`'s map, from upstream's
history and changelog. When it has versions to record, GitHub makes that
commit through its API on a new `sync/upstream-versions-*` branch, and the
sync squashes the branch's pull request into `canary` before it merges
upstream; a record that fails holds the sync's own merge back. A changelog
that can't be fetched or parsed, or a damaged map, leaves the map unchanged
and doesn't stop the merge.
`python3 -I scripts/fork/sync-upstream.py versions --upstream-ref upstream/main`
shows what it would record.

Upstream reaches `canary` only through a pull request from
`yetanotherbrowser:main`, labeled `upstream-sync`. When the merge is clean and
upstream's new commits change nothing under `.github/workflows/` or
`.github/actions/`, the sync has GitHub merge that pull request with a merge
commit titled `chore(upstream): Merge upstream X.Y.Z into canary`, pinned to
the upstream commit it checked; if upstream moved since, the next hourly run
tries again. It leaves the pull request to the sync routine when the merge
conflicts, when those paths change, or when GitHub refuses the merge, and it
doesn't merge one labeled `sync-hold`. `main` stays a fast-forward push; when
GitHub refuses it, for workflow changes or the branch's rules, the sync opens
the same kind of pull request into `main`. The sync starts the sync routine by
calling the routine's fire URL, once for each sync pull request and head
commit: a hidden marker in the pull request's body records the commit it fired
for, written only after the call succeeds. A failed call fails the run, and
the next hourly run tries again. The call runs in its own job, with no
repository code, under the `sync` environment, which holds the
`ROUTINE_FIRE_TOKEN` secret and the `ROUTINE_ID` variable. The sync routine
resolves the pull request, checks the CI changes, and lands it: `main` by
fast-forward, `canary` through a pull request with a merge commit, never by a
push. It signs its conflict merges with an SSH signing key on Serubin's
account, pushes them to a `sync/canary-<sha>` branch and lands that branch's
pull request. It must not push a `sync/**` branch whose diff touches
`.github/` until Serubin approves it. Never squash or merge such a pull
request by hand; the label `sync-hold` pauses it. CI runs on `main` are
cancelled as soon as they're requested
(`.github/workflows/cancel-main-ci.yml`). The logic is
`scripts/fork/sync-upstream.py`, tested by
`python3 -I scripts/fork/test_sync_upstream.py`.

## Build and test

- `./build.sh` builds Yab Dev, ad hoc signed, with no update feed, no
  telemetry, no Store and no sync. That is the build to work on.
- `swift test --filter Suite` runs one suite. Run the suites your change
  touches before you send it.
- `scripts/swift-parse-check` runs from `.githooks/pre-commit`
  (`git config core.hooksPath .githooks`) and stops a commit with a Swift
  syntax error. It does not check types: after changing a signature or an
  optional, find every caller.
- `./design-check --file PATH` checks a Swift file against the design
  system (shared frames, buttons, key marks). Fix what it reports.

## How much proof a change needs

Pick the lowest level that fits:

1. **None.** Docs, copy, colors, spacing, constants. Commit.
2. **Compile.** A small code change with nothing to look at: build it and
   run the suites around it.
3. **Before and after.** A reported bug, visible behavior, motion,
   performance, anything a release note will claim: show the broken state
   and the fixed one (screenshots, a recording, numbers).

Never call a bug fixed without having run the scenario that showed it.

## Menu actions stay discoverable in the command field

A new or renamed menu action is not done until the same action is indexed
in the command field (`Command` in `Sources/Fast/Query.swift`): its names
and aliases, when it is available, its toggle state and its shortcut. An
exact match must show above history and web suggestions. Add tests for the
real composed order of `Browser.offers`.

## Settings stay changeable by Yab's own agent

A new or renamed row in `SettingsIndex.swift` must be classified in
`Sources/Fast/NativeActions.swift`; `NativeControlTests`
(`everySettingsRowIsClassified`) fails until it is. Plain switches go in
`NativeSetting.all`; lists and per-site settings are native actions with
undo; the person's own decisions (privacy, passwords, AI consent,
permissions) go in `NativeActions.controlled`.

## Writing

- American English in the app, docs and commits. No em dashes: use a comma,
  a colon or a new sentence.
- No explanatory captions under settings, titles or pickers; a second line
  only for data.
- Visible changes (menus, layout, icons, colors, motion, copy) need a
  maintainer's yes on a picture before the code: open an issue with the
  screen as it is and your proposal.

## Incremental build failures

Yab Dev uses an optimized debug build in `.build/dev-optimized`; release and
`YAB_WMO=1` use whole-module optimization. Never combine `-c release` with
`-no-whole-module-optimization`. For `unable to open dependencies file`,
read the actual command and output-file map before retrying, and fix a mode
mismatch in `build.sh` instead of clearing caches. See
https://github.com/swiftlang/swift/issues/70995.
