#!/usr/bin/env python3
"""Which Pane flavors canary should release, and the version a release run takes.

usage: python3 -I scripts/fork/release-plan.py sync --releases FILE --runs FILE --head SHA --upstream VERSION --upstream-ref REF
       python3 -I scripts/fork/release-plan.py revision --refs FILE --upstream VERSION --engines all|webkit --sha SHA
       python3 -I scripts/fork/release-plan.py matrix --engines all|webkit --latest FLAVOR
"""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys

# Loaded by path: under `python3 -I` the script's own directory isn't on sys.path.
_spec = importlib.util.spec_from_file_location("upstream_version", Path(__file__).resolve().with_name("upstream-version.py"))
upstream_version = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(upstream_version)
parse = upstream_version.parse

# Every flavor Pane has shipped: the suffix its tags carry and the feed its installs follow, in dispatch order.
FLAVORS = {"chromium": {"suffix": "", "feed_dir": "pane"},
           "webkit": {"suffix": "-webkit", "feed_dir": "pane/webkit"}}
# The flavors releases build. To build Chromium again, add "chromium" here and to release.yml's `engines` options.
RELEASED = ("webkit",)
TAG = re.compile(r"v(?P<upstream>\d+(?:\.\d+)*)-r(?P<r>\d+)(?P<suffix>-webkit)?")
# Fork commits that touch only these don't warrant a signed build.
EXCLUDES = [":(exclude)*.md", ":(exclude)docs", ":(exclude).github", f":(exclude){upstream_version.MAP_PATH}"]
# Job conclusions that mean the job ran to the end, or never had to.
FINISHED = {"success", "skipped", "neutral"}


class PlanError(Exception):
    pass


def parse_tag(name):
    """(upstream, r, flavor) of a canary release tag, or None for any other tag."""
    match = TAG.fullmatch(name)
    if not match:
        return None
    flavor = "webkit" if match["suffix"] else "chromium"
    return match["upstream"], int(match["r"]), flavor


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout.strip()


class Repo:
    """The checkout's view of tags and commits; tests swap in a fake."""

    def __init__(self, upstream_ref):
        self.upstream_ref = upstream_ref

    def commit(self, tag):
        return git("rev-parse", f"refs/tags/{tag}^{{commit}}")

    def version_at(self, tag):
        """The upstream version the tag's commit computes, or None when that fails."""
        try:
            return upstream_version.version_at(self.commit(tag))[0]
        except (subprocess.CalledProcessError, upstream_version.VersionError):
            return None

    def fork_changes(self, base, head):
        return int(git("rev-list", "--no-merges", "--count", f"{base}..{head}", f"^{self.upstream_ref}",
                       "--", ".", *EXCLUDES))


def newest_tags(releases):
    """Each flavor's newest published canary release tag."""
    newest = {}
    shipped = [r for r in releases if not r.get("isDraft") and not r.get("isPrerelease")]
    for release in sorted(shipped, key=lambda r: (r["publishedAt"], r["tagName"])):
        parsed = parse_tag(release["tagName"])
        if parsed:
            newest[parsed[2]] = release["tagName"]
    return newest


def failed_here(flavor, runs):
    """Why the flavor's last attempt at this commit stops a timed retry, or None.

    `runs` are this commit's release runs, newest first, with their jobs.
    """
    for run in runs:
        jobs = {job["name"]: job.get("conclusion") or "-" for job in run.get("jobs", [])}
        build = jobs.get(f"Build {flavor}")
        if build is not None:
            return None if build in FINISHED else f"run {run['databaseId']} build {flavor} ended {build}"
        meta = jobs.get("Version and flavors")
        if meta is not None and meta not in FINISHED:
            return f"run {run['databaseId']} ended {meta} before building"
    return None


def decide_flavor(flavor, tag, runs, head, upstream, repo):
    """(release?, reason) for one flavor."""
    if tag is None:
        reason = "no release yet"
    else:
        base = repo.commit(tag)
        # Old labels run ahead of their code, and pre-map labels run behind it.
        was = upstream_version.baseline(parse_tag(tag)[0], repo.version_at(tag))
        if parse(upstream) < parse(was):
            return False, f"upstream {upstream} is below {tag}'s {was}; not releasing"
        if parse(upstream) > parse(was):
            reason = f"upstream {was} -> {upstream} since {tag}"
        elif base == head:
            return False, f"{tag} is canary's head and upstream is still {upstream}"
        else:
            changed = repo.fork_changes(base, head)
            if changed == 0:
                return False, f"nothing new since {tag} beyond upstream commits"
            reason = f"fork changes since {tag}: {changed}"
    blocked = failed_here(flavor, runs)
    if blocked:
        return False, f"{reason}, but {blocked}; not retrying on a timer"
    return True, reason


def plan_sync(releases, runs, head, upstream, repo):
    newest = newest_tags(releases)
    runs = sorted((r for r in runs if r.get("headSha") == head), key=lambda r: r["createdAt"], reverse=True)
    flavors = []
    for flavor in RELEASED:
        release, reason = decide_flavor(flavor, newest.get(flavor), runs, head, upstream, repo)
        flavors.append({"flavor": flavor, "release": release, "reason": reason})
    chosen = [f["flavor"] for f in flavors if f["release"]]
    engines = "all" if len(RELEASED) > 1 and len(chosen) == len(RELEASED) else chosen[0] if chosen else "none"
    return {"engines": engines, "flavors": flavors}


def building(engines):
    """The flavors a run of `engines` builds, in FLAVORS order."""
    if engines != "all" and engines not in FLAVORS:
        raise PlanError(f"unknown engines: {engines}")
    if engines != "all" and engines not in RELEASED:
        raise PlanError(f"{engines} isn't released (RELEASED in scripts/fork/release-plan.py)")
    return [f for f in FLAVORS if f in RELEASED and engines in ("all", f)]


def plan_matrix(engines, latest):
    """The build matrix for `engines`, and the feeds that serve each flavor's installs.

    A released flavor serves its own feed_dir; an unreleased flavor's feed_dir is served by `latest`.
    """
    if latest not in RELEASED:
        raise PlanError(f"LATEST_FLAVOR is {latest}, which isn't released (RELEASED in scripts/fork/release-plan.py)")
    include = [{"flavor": f, "feed_dir": FLAVORS[f]["feed_dir"], "suffix": FLAVORS[f]["suffix"]}
               for f in building(engines)]
    feeds = " ".join(f"{f if f in RELEASED else latest}:{FLAVORS[f]['feed_dir']}" for f in FLAVORS)
    return {"matrix": {"include": include}, "feeds": feeds}


def plan_revision(refs, upstream, engines, sha):
    """The r-numbered version a canary run of `engines` at `sha` takes.

    `refs` maps tag name to the commit it points at, or None when that isn't known.
    """
    building_now = building(engines)
    tags = {}
    for name, commit in refs.items():
        parsed = parse_tag(name)
        if parsed and parsed[0] == upstream:
            tags[(parsed[1], parsed[2])] = commit
    last = max((r for r, _ in tags), default=0)
    at_last = {flavor: commit for (r, flavor), commit in tags.items() if r == last}
    # Fill in the flavors rN lacks when every flavor it has was built from this same commit.
    fills = last > 0 and not any(f in at_last for f in building_now) and all(c == sha for c in at_last.values())
    r = last if fills else last + 1
    version = f"{upstream}-r{r}"
    for flavor in building_now:
        tag = f"v{version}{FLAVORS[flavor]['suffix']}"
        if (r, flavor) in tags:
            raise PlanError(f"tag {tag} already exists")
    return version


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def main():
    args = argparse.ArgumentParser()
    commands = args.add_subparsers(dest="command", required=True)
    sync = commands.add_parser("sync")
    sync.add_argument("--releases", required=True, help="gh release list --json tagName,publishedAt,isDraft,isPrerelease")
    sync.add_argument("--runs", required=True, help="release.yml runs on canary: databaseId, headSha, createdAt, jobs")
    sync.add_argument("--head", required=True)
    sync.add_argument("--upstream", required=True)
    sync.add_argument("--upstream-ref", required=True)
    revision = commands.add_parser("revision")
    revision.add_argument("--refs", required=True, help="gh api repos/R/git/matching-refs/tags/vX-r")
    revision.add_argument("--upstream", required=True)
    revision.add_argument("--engines", required=True)
    revision.add_argument("--sha", required=True)
    matrix = commands.add_parser("matrix")
    matrix.add_argument("--engines", required=True)
    matrix.add_argument("--latest", required=True)
    opts = args.parse_args()
    try:
        if opts.command == "sync":
            plan = plan_sync(load(opts.releases), load(opts.runs), opts.head, opts.upstream, Repo(opts.upstream_ref))
            print(json.dumps(plan))
        elif opts.command == "matrix":
            print(json.dumps(plan_matrix(opts.engines, opts.latest)))
        else:
            # An annotated tag's object is the tag, not a commit; leave it unknown so it never matches.
            refs = {ref["ref"].removeprefix("refs/tags/"): ref["object"]["sha"] if ref["object"]["type"] == "commit"
                    else None for ref in load(opts.refs)}
            print(plan_revision(refs, opts.upstream, opts.engines, opts.sha))
    except (PlanError, subprocess.CalledProcessError) as error:
        detail = getattr(error, "stderr", "") or ""
        print(f"release-plan: {error} {detail}".strip(), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
