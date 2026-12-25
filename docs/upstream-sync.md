# Upstream sync

How the hourly "Sync upstream" workflow (`.github/workflows/sync-upstream.yml`)
keeps `main` and `canary` current. The rules for working on the fork are in
`AGENTS.md`; the merge logic is `scripts/fork/sync-upstream.py`.

## Who pushes what

- `main` mirrors upstream's `main` exactly. The `mirror` job fast-forwards it
  with a write deploy key, because the "Main mirror" ruleset (id 29776298:
  deletion, non-fast-forward, required signatures) refuses everyone else, and
  upstream's commits are unsigned. GitHub won't take the Actions app as a
  bypass actor on a personal repository, so the key is the bypass actor.
- `canary` is merged with upstream by the `sync` job (`--no-mirror`), with the
  workflow's own token. It never touches `main`, and opens no pull request
  into it.
- The two jobs have no `needs` between them: a failed mirror doesn't hold up a
  canary merge or a release.

## The mirror job

It runs in the `main-mirror` environment, with `permissions: {}`, and holds
the one secret `MAIN_MIRROR_SSH_KEY`. It has no `uses:` steps and no checkout,
so no action or repository code runs beside the key.

- The key is written under `$RUNNER_TEMP` with `umask 077`, kept out of argv,
  and removed by a final `if: always()` step.
- SSH uses `IdentitiesOnly=yes` and `StrictHostKeyChecking=yes` against
  GitHub's published host keys, pinned in the workflow
  (https://api.github.com/meta, `ssh_keys`). Nothing is scanned at run time.
  If GitHub rotates a key, update the three lines in the job.
- It fetches upstream's `main` over anonymous https and the fork's `main` over
  SSH into an empty repository, and stops with an error unless the fork's
  `main` is an ancestor of upstream's tip. It then pushes
  `<tip>:refs/heads/main` without force, since the bypass also skips the
  ruleset's non-fast-forward rule. When `main` is already at the tip it does
  nothing.
- If `main` has commits upstream doesn't, the job fails. Reset it by hand.

Upstream's `.github` changes reach `main` with no review; that was a choice.

### Accepted risks

- A leaked key can push anywhere the rulesets allow, workflow files included.
  Isolation is the mitigation.
- Pushes made with a deploy key start workflows; pushes made with `GITHUB_TOKEN`
  don't. Each mirror push therefore runs upstream's `main` workflows in the
  fork, unreviewed. Today those are `ci.yml` (cancelled right away by
  `cancel-main-ci.yml`) and `labels.yml`. The repository has no repository-level
  secrets, but a future upstream workflow could ask for a write `GITHUB_TOKEN`.

## One-time owner setup

Do these in order, before this change reaches `canary`: a run that names a
missing environment makes GitHub create it with no branch limit.

1. Create the `main-mirror` environment, with deployment branches limited to
   `canary`.
2. Generate a dedicated ed25519 key pair with no passphrase, and add the public
   half as a deploy key with write access.
3. Store the private half as the `MAIN_MIRROR_SSH_KEY` secret on that
   environment, not on the repository, then delete the local copy.
4. Add "Deploy keys" (`DeployKey`, mode always) as a bypass actor on ruleset
   29776298. It covers every write deploy key on the repository, so keep only
   this one.
5. After merging, run "Sync upstream" by hand and check that `main` equals
   upstream's tip.

## Tests

`python3 -I scripts/fork/test_sync_upstream.py`. `MirrorJobTest` runs the
job's actual script from the workflow against scratch repositories, with git
`insteadOf` settings in place of both URLs. A live SSH push can't be tested
until the setup above is done.
