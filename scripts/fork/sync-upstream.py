#!/usr/bin/env python3
"""Sync upstream into the fork: fast-forward main, land upstream in canary through pull requests, and leave the rest to the sync routine.

usage: python3 -I scripts/fork/sync-upstream.py sync --repo OWNER/REPO --upstream-repo OWNER/REPO --upstream-url URL [--branch main] [--merge-into canary] [--review-path PATH ...] [--changelog URL|DIR] [--now ISO-8601]
       python3 -I scripts/fork/sync-upstream.py versions --upstream-ref REF [--canary REV] [--changelog URL|DIR] [--now ISO-8601]
       python3 -I scripts/fork/sync-upstream.py mark-fired --repo OWNER/REPO --fired JSON
"""
import argparse
import base64
import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zoneinfo

# Loaded by path: under `python3 -I` the script's own directory isn't on sys.path.
_spec = importlib.util.spec_from_file_location("upstream_version", Path(__file__).resolve().with_name("upstream-version.py"))
upstream_version = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(upstream_version)
parse = upstream_version.parse
MAP_PATH = upstream_version.MAP_PATH

# GitHub refuses the first; a local composite action runs inside workflows with their tokens, so it gets the same review.
REVIEW_PATHS = [".github/workflows/", ".github/actions/"]
LABEL = "upstream-sync"
HOLD = "sync-hold"
SHA = re.compile(r"[0-9a-f]{40}")
# The pull request body remembers the head commit the sync routine was last fired for.
MARKER = re.compile(r"^<!-- sync-routine-fired: ([0-9a-f]{40}) -->[ \t\r]*$", re.M)
# The reason the body was last written for; a reused pull request is rewritten when it changes.
REASON = re.compile(r"^<!-- sync-reason: ([a-z-]+) -->[ \t\r]*$", re.M)
MAX_FIRE_TEXT = 65536
REFUSED = re.compile(r"without\s+`?workflows`?\s+permission")
RULES = re.compile(r"\bGH0(?:06|13)\b|repository rule violations|protected branch", re.I)
RECORD_BRANCH = "sync/upstream-versions"
# GitHub computes a pull request's mergeability in the background after it or its base changes.
MERGEABLE_WAIT = 60
MERGEABLE_POLL = 3
MOVED = "its head moved after the sync checked it"
VERSION = re.compile(r"\d+(\.\d+)+")
MAX_LISTED = 30
BOT = "github-actions[bot]"
PR_SETTING = "Allow GitHub Actions to create and approve pull requests"

# Upstream's changelog is untrusted: only what these match is ever used or printed.
CHANGELOG = "https://yetanotherbrowser.com/changelog"
TIMEOUT = 10
SITE_DEADLINE = 60
MAX_BODY = 2 * 1024 * 1024
MAX_PAGES = 6
PART = r"(0|[1-9][0-9]{0,3})"
FEED_LINK = re.compile(rf"<link>https://yetanotherbrowser\.com/changelog/{PART}\.{PART}</link>")
BUILD_ENTRY = re.compile(rf'<a href="/changelog/nightly/([0-9]{{12}})">({PART}\.{PART}\.{PART})</a>')
META = '<div class="cl-meta">'
RELEASE_VERSION = re.compile(rf"{PART}\.{PART}\.{PART}")
STAMP_ZONE = "America/Los_Angeles"
# How long after a build's stamp upstream's main is taken to hold its code.
SETTLE = datetime.timedelta(hours=3)


class SyncError(Exception):
    pass


def git(*args, cwd=None, ok=(0,)):
    done = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if done.returncode not in ok:
        raise SyncError(f"git {' '.join(args[:2])} failed: {(done.stderr or done.stdout).strip()}")
    return done


def names(output):
    return sorted({name for name in output.split("\0") if name})


def summarize(line):
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(line + "\n")


def say(line):
    print(line)
    summarize(line)


def notice(line):
    print(f"::notice::{line}")
    summarize(line)


def warn(line):
    print(f"::warning::{line}")
    summarize(line)


def report(message):
    print(f"::error::{message}")
    summarize(message)


def gh_run(*args):
    return subprocess.run(["gh", "api", *args], capture_output=True, text=True)


def gh(*args):
    done = gh_run(*args)
    if done.returncode != 0:
        method, endpoint = args[1:3] if args[0] == "-X" else ("GET", args[0])
        if "HTTP 403" in done.stderr and method == "POST" and endpoint.endswith("/pulls"):
            raise SyncError(f"GitHub refused the pull request call (403); turn on '{PR_SETTING}' "
                            "in Settings > Actions > General.")
        raise SyncError(f"gh api {method} {endpoint} failed: {done.stderr.strip()}")
    return json.loads(done.stdout) if done.stdout.strip() else None


def one_line(text, limit=300):
    """GitHub's answer, flattened so it can't start a workflow command of its own."""
    return " ".join(text.split())[:limit] or "no reason given"


def label_names(pr):
    return {label["name"] for label in pr.get("labels", [])}


class SiteError(Exception):
    """Why the changelog couldn't be read, in words that hold nothing the server sent."""


class OnSite(urllib.request.HTTPRedirectHandler):
    def __init__(self, base):
        self.base = base

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not newurl.startswith(f"{self.base}/"):
            return None
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def fetch_text(base, name):
    """`name` under `base`, which is a URL or, for tests and offline runs, a directory."""
    url = f"{base}/{name}"
    try:
        if "://" in base:
            request = urllib.request.Request(url, headers={"User-Agent": "yab-fork-sync"})
            with urllib.request.build_opener(OnSite(base)).open(request, timeout=TIMEOUT) as response:
                if response.status != 200:
                    raise SiteError(f"{url}: HTTP {int(response.status)}")
                body = response.read(MAX_BODY + 1)
                # A cut-off body would hide older versions behind newer ones.
                if len(body) <= MAX_BODY and response.length:
                    raise SiteError(f"{url}: truncated")
        else:
            with open(Path(base, name), "rb") as f:
                body = f.read(MAX_BODY + 1)
        if len(body) > MAX_BODY:
            raise SiteError(f"{url}: over {MAX_BODY} bytes")
        return body.decode("utf-8")
    except SiteError:
        raise
    except urllib.error.HTTPError as error:
        raise SiteError(f"{url}: HTTP {int(error.code)}") from None
    except Exception as error:
        raise SiteError(f"{url}: {type(error).__name__}") from None


def feed_minors(feed):
    """The (major, minor) of every Mac release the feed links."""
    if not feed.rstrip().endswith("</rss>"):
        raise SiteError("the feed is incomplete")
    minors = {(int(major), int(minor)) for major, minor in FEED_LINK.findall(feed)}
    if not minors:
        raise SiteError("the feed links no release")
    return sorted(minors)


def stamp_time(stamp):
    """A build stamp, a wall-clock time in upstream's zone, as UTC."""
    zone = zoneinfo.ZoneInfo(STAMP_ZONE)
    wall = datetime.datetime(int(stamp[:4]), *(int(stamp[i:i + 2]) for i in range(4, 12, 2)))
    utc = wall.replace(tzinfo=zone).astimezone(datetime.timezone.utc)
    if utc.astimezone(zone).replace(tzinfo=None) != wall:
        raise ValueError("the clocks skipped that time")
    utc + SETTLE  # A stamp too late to settle overflows here, where it's caught.
    return utc


def page_builds(page, minor):
    """[(version, stamp time)] of the builds one release page lists."""
    where = f"the {minor[0]}.{minor[1]} page"
    if page.count(META) != 1:
        raise SiteError(f"{where} has no single build list")
    block, closed, _ = page.split(META)[1].partition("</div>")
    entries = list(BUILD_ENTRY.finditer(block))
    if not closed or "<div" in block or not entries or len(entries) != len(re.findall(r"<a\b", block)):
        raise SiteError(f"{where}'s build list doesn't parse")
    builds = []
    for entry in entries:
        stamp, version = entry[1], entry[2]
        if parse(version)[:2] != minor:
            raise SiteError(f"{where} lists another release's build")
        try:
            builds.append((version, stamp_time(stamp)))
        except (ValueError, OverflowError, zoneinfo.ZoneInfoNotFoundError) as error:
            raise SiteError(f"{where}'s build stamp: {type(error).__name__}") from None
    return builds


def read_changelog(base, since):
    """{version: earliest build time} of the releases from `since`'s minor on."""
    wanted = [m for m in feed_minors(fetch_text(base, "feed.xml")) if m >= parse(since)[:2]]
    if len(wanted) > MAX_PAGES:
        raise SiteError(f"the feed lists {len(wanted)} releases to read, over the limit of {MAX_PAGES}")
    builds = {}
    for major, minor in wanted:
        name = f"{major}.{minor}.html" if "://" not in base else f"{major}.{minor}"
        for version, at in page_builds(fetch_text(base, name), (major, minor)):
            builds[version] = min(at, builds.get(version, at))
    return builds


def site_builds(base, since):
    """read_changelog under one deadline: a socket timeout alone doesn't stop a server that trickles."""
    done = []

    def work():
        try:
            done.append((read_changelog(base, since), None))
        except Exception as error:
            done.append((None, error))

    thread = threading.Thread(target=work, daemon=True)
    thread.start()
    thread.join(SITE_DEADLINE)
    if not done:
        raise SiteError(f"{base}: TimeoutError")
    builds, error = done[0]
    if isinstance(error, SiteError):
        raise error
    if error:
        raise SiteError(f"{base}: {type(error).__name__}")
    return builds


def upstream_history(ref):
    """[(sha, committer time)] of the ref's first-parent line, newest first."""
    out = git("log", "--first-parent", "--format=%H %ct", ref, "--").stdout
    return [(sha, int(at)) for sha, at in (line.split() for line in out.splitlines())]


def upstream_bumps(ref, above):
    """{version: oldest first-parent commit that changed VERSION to it}, for versions above `above`."""
    def version(rev):
        done = git("show", f"{rev}:VERSION", ok=(0, 128))
        return done.stdout.strip() if done.returncode == 0 else None

    bumps = {}
    for sha in reversed(git("log", "--first-parent", "--format=%H", ref, "--", "VERSION").stdout.split()):
        now = version(sha)
        if (now and RELEASE_VERSION.fullmatch(now) and parse(now) > parse(above) and now not in bumps
                and version(f"{sha}^") != now):
            bumps[now] = sha
    return bumps


def decide(recorded, builds, bumps, history, now, is_ancestor):
    """What to do with each version above the map's highest, ascending.

    `recorded` is the map, `builds` {version: build time}, `bumps` {version: sha}, `history` upstream's
    first-parent (sha, committer time) newest first. Returns (kind, version, detail) with kind "record"
    (detail: sha), "wait" (detail: when) or "refuse" (detail: why).
    """
    previous = recorded[-1] if recorded else None
    decisions = []
    for version in sorted(set(builds) | set(bumps), key=parse):
        if recorded and parse(version) <= parse(recorded[-1][0]):
            continue
        sha = bumps.get(version)
        if sha is None:
            moment = builds[version] + SETTLE
            if moment > now:
                # Nothing above a waiting version is recorded, or it could never be.
                decisions.append(("wait", version, moment))
                break
            # The first of equals is the one nearer the tip.
            sha = max((c for c in history if c[1] <= moment.timestamp()), key=lambda c: c[1], default=(None,))[0]
            if sha is None:
                decisions.append(("refuse", version, "upstream has no commit that old"))
                continue
            if previous:
                (major, minor), (was_major, was_minor) = parse(version)[:2], parse(previous[0])[:2]
                if major != was_major or minor > was_minor + 2:
                    decisions.append(("refuse", version, f"too far above {previous[0]}; add it to the map by hand"))
                    continue
        if previous and (sha == previous[1] or not is_ancestor(previous[1], sha)):
            decisions.append(("refuse", version, f"{sha[:12]} has nothing past {previous[0]}'s commit"))
            continue
        decisions.append(("record", version, sha))
        previous = (version, sha)
    return decisions


def plan_versions(recorded, ref, changelog, now):
    """decide() against upstream's `ref` and the changelog; SiteError when the changelog can't be read."""
    since = recorded[-1][0]
    builds = site_builds(changelog, since)

    def is_ancestor(older, newer):
        return git("merge-base", "--is-ancestor", older, newer, ok=(0, 1, 128)).returncode == 0

    return decide(recorded, builds, upstream_bumps(ref, since), upstream_history(ref), now, is_ancestor)


def decision_line(kind, version, detail):
    if kind == "record":
        return f"record {version} {detail}"
    if kind == "wait":
        return f"wait {version} until {detail.strftime('%Y-%m-%dT%H:%MZ')}"
    return f"refuse {version}: {detail}"


def recorded_at(rev):
    """The map in `rev`'s tree; [] when there is none, ValueError when it's damaged."""
    return upstream_version.parse_map(upstream_version.file_at(upstream_version.resolve(rev), MAP_PATH) or "")


def current_time(now):
    return now or datetime.datetime.now(datetime.timezone.utc)


class Sync:
    def __init__(self, opts):
        self.repo = opts.repo
        self.branch = opts.branch
        self.merge_into = opts.merge_into
        self.paths = REVIEW_PATHS + [p for p in opts.review_path or [] if p not in REVIEW_PATHS]
        self.head = f"{opts.upstream_repo.split('/')[0]}:{opts.branch}"
        self.upstream_url = opts.upstream_url
        self.changelog = opts.changelog
        self.now = opts.now
        self.failed = []
        self.fire = []
        server, repo, run = (os.environ.get(k) for k in ("GITHUB_SERVER_URL", "GITHUB_REPOSITORY", "GITHUB_RUN_ID"))
        self.run_url = f"{server}/{repo}/actions/runs/{run}" if server and repo and run else None
        self.tip = None

    def error(self, branch, message):
        report(message)
        self.failed.append(branch)

    def fetch(self):
        # An empty extraheader keeps the fork's push credential off the upstream fetch.
        git("-c", "http.https://github.com/.extraheader=", "fetch", "--no-tags", self.upstream_url,
            f"+refs/heads/{self.branch}:refs/remotes/upstream/{self.branch}")
        git("fetch", "--no-tags", "origin",
            *(f"+refs/heads/{b}:refs/remotes/origin/{b}" for b in (self.branch, self.merge_into)))
        self.tip = git("rev-parse", f"refs/remotes/upstream/{self.branch}").stdout.strip()

    def short(self):
        return git("rev-parse", "--short", self.tip).stdout.strip()

    def is_ancestor(self, older, newer):
        return git("merge-base", "--is-ancestor", older, newer, ok=(0, 1)).returncode == 0

    def review_files(self, span):
        """Review-path files that commits in `span` touch; a merge counts against every parent."""
        return names(git("log", "-m", "-z", "--format=", "--name-only", span, "--", *self.paths).stdout)

    def body(self, base, reason, files):
        short = self.short()
        lead = {
            "conflicts": f"Merging upstream `{self.branch}` ({short}) into `{base}` conflicts in:",
            "workflows": f"Upstream `{self.branch}` ({short}) changes CI configuration, which the sync can't push:",
            "refused": f"GitHub refused the sync's push of upstream `{self.branch}` ({short}) to `{base}`; "
                       "it changes workflow files.",
            "rules": f"The rules on `{base}` refused the sync's push of upstream `{self.branch}` ({short}).",
            "clean": f"Upstream `{self.branch}` ({short}) merges cleanly into `{base}`, so the sync merges this "
                     "pull request itself. If it is still open, GitHub refused that merge and the sync routine "
                     "lands it.",
        }[reason]
        lines = [lead, ""]
        # A newline in an upstream file name could otherwise forge a marker line.
        lines += [f"- `{re.sub('[\\r\\n]', ' ', f).replace('`', chr(39))}`" for f in files[:MAX_LISTED]]
        if len(files) > MAX_LISTED:
            lines.append(f"- and {len(files) - MAX_LISTED} more")
        if files:
            lines.append("")
        lines.append(f"Lands as a fast-forward of `{base}`; never merge or squash." if base == self.branch
                     else f"Lands as a merge commit into `{base}`; never squash.")
        if self.run_url:
            lines += ["", f"Opened by {self.run_url}"]
        lines += ["", f"<!-- sync-reason: {reason} -->"]
        return "\n".join(lines)

    def open_pr(self, base, head):
        """The sync's open pull request from `head` into `base`; GitHub allows no second one."""
        open_prs = gh(f"repos/{self.repo}/pulls?state=open&base={base}&head={head}")
        if not open_prs:
            return None
        number = open_prs[0]["number"]
        author = (open_prs[0].get("user") or {}).get("login")
        if author != BOT:
            raise SyncError(f"{base}: pull request #{number} from {head} was opened by {author}, "
                            f"not {BOT}; close it so the sync can open its own.")
        return open_prs[0]

    def create_pr(self, head, base, title, body):
        # GitHub answers 422 for a head in another organization's fork unless this is a boolean false (-F).
        return gh("-X", "POST", f"repos/{self.repo}/pulls", "-f", f"head={head}", "-f", f"base={base}",
                  "-f", f"title={title}", "-f", f"body={body}", "-F", "maintainer_can_modify=false")

    def upstream_pr(self, base, reason, files):
        """The labeled pull request from the upstream branch into `base`, opened for `reason` if there is none."""
        pr = self.open_pr(base, self.head)
        if pr:
            if LABEL not in label_names(pr):
                self.label(pr["number"])
            notice(f"{base}: pull request #{pr['number']} is open")
            if REASON.findall(pr.get("body") or "")[-1:] != [reason]:
                pr = self.rewrite(pr, base, reason, files)
            return pr
        title = (f"Mirror upstream {self.branch} to {base}" if base == self.branch
                 else f"Sync upstream {self.branch} into {base}")
        pr = self.create_pr(self.head, base, title, self.body(base, reason, files))
        self.label(pr["number"])
        notice(f"{base}: opened pull request #{pr['number']} ({reason})")
        return pr

    def rewrite(self, pr, base, reason, files):
        """Rewrite a reused pull request's body for `reason`, keeping the routine's marker."""
        body = self.body(base, reason, files)
        fired = MARKER.findall(pr.get("body") or "")[-1:]
        if fired:
            body += f"\n\n<!-- sync-routine-fired: {fired[0]} -->"
        patched = gh("-X", "PATCH", f"repos/{self.repo}/pulls/{pr['number']}", "-f", f"body={body}")
        notice(f"{base}: pull request #{pr['number']} now says why: {reason}")
        return pr | {"body": (patched or {}).get("body", body)}

    def ensure_pr(self, base, reason, files):
        """Leave the upstream branch's pull request into `base` to the sync routine."""
        self.queue_fire(self.upstream_pr(base, reason, files), base, reason)

    def label(self, number):
        gh("-X", "POST", f"repos/{self.repo}/issues/{number}/labels", "-f", f"labels[]={LABEL}")

    def queue_fire(self, pr, base, reason):
        """Queue the sync routine for a pull request whose head it hasn't been fired for."""
        sha = (pr.get("head") or {}).get("sha")
        if not (isinstance(sha, str) and SHA.fullmatch(sha)):
            notice(f"{base}: pull request #{pr['number']} has no head commit yet; not firing")
        elif HOLD not in label_names(pr) and MARKER.findall(pr.get("body") or "")[-1:] != [sha]:
            self.fire.append({"number": pr["number"], "base": base, "head_sha": sha, "reason": reason})

    def write_outputs(self):
        """The fire job sends `fire_body` as is, so it holds nothing upstream can word."""
        lines = [f"Upstream sync pull requests in {self.repo} for the sync routine:"]
        lines += [f"- #{p['number']}: base {p['base']}, head {self.head} at {p['head_sha']}, reason: {p['reason']}"
                  for p in self.fire]
        if self.run_url:
            lines.append(f"Sync run: {self.run_url}")
        text = "\n".join(lines)
        if len(text) > MAX_FIRE_TEXT:
            raise SyncError(f"the fire text is {len(text)} characters, over the limit of {MAX_FIRE_TEXT}")
        path = os.environ.get("GITHUB_OUTPUT")
        if path:
            fire = [{key: p[key] for key in ("number", "base", "head_sha")} for p in self.fire]
            with open(path, "a", encoding="utf-8") as f:
                f.write(f"fire={json.dumps(fire)}\nfire_body={json.dumps({'text': text})}\n")

    def merge_pr(self, number, method, title, message, sha):
        """Have GitHub merge pull request `number` at head `sha`; None when it did, MOVED or why it didn't."""
        path = f"repos/{self.repo}/pulls/{number}"
        deadline = time.monotonic() + MERGEABLE_WAIT
        try:
            while (pr := gh(path)).get("mergeable") is None and time.monotonic() < deadline:
                time.sleep(MERGEABLE_POLL)
        except SyncError as error:
            return str(error)
        if (pr.get("head") or {}).get("sha") != sha:
            return MOVED
        if pr.get("mergeable") is False:
            return f"GitHub can't merge it ({one_line(str(pr.get('mergeable_state') or 'unknown'))})"
        # `sha` pins the head the sync checked: GitHub answers 409 if the branch has moved since.
        done = gh_run("-X", "PUT", f"{path}/merge", "-f", f"merge_method={method}", "-f", f"commit_title={title}",
                      "-f", f"commit_message={message}", "-f", f"sha={sha}")
        if done.returncode != 0:
            return MOVED if "HTTP 409" in done.stderr else one_line(done.stderr)
        try:
            merged = json.loads(done.stdout).get("merged")
        except (ValueError, AttributeError):
            merged = None
        return None if merged is True else "GitHub didn't confirm the merge"

    def push(self, base, source):
        """Push source to base, or open its pull request when GitHub refuses it."""
        done = git("push", "origin", f"{source}:refs/heads/{base}", ok=(0, 1))
        if done.returncode == 0:
            return True
        for reason, refusal in (("refused", REFUSED), ("rules", RULES)):
            if refusal.search(done.stderr):
                self.ensure_pr(base, reason, [])
                return False
        raise SyncError(f"push to {base} was rejected: {done.stderr.strip()}")

    def sync_mirror(self):
        mirror = f"origin/{self.branch}"
        if git("rev-parse", mirror).stdout.strip() == self.tip:
            say(f"{self.branch}: up to date")
        elif not self.is_ancestor(mirror, self.tip):
            self.error(self.branch, f"{self.branch} has commits upstream doesn't; reset it to upstream "
                                    f"{self.branch} by hand.")
        elif files := self.review_files(f"{mirror}..{self.tip}"):
            self.ensure_pr(self.branch, "workflows", files)
        else:
            if self.push(self.branch, self.tip):
                say(f"{self.branch}: fast-forwarded to {self.short()}")

    def version(self):
        done = git("show", f"{self.tip}:VERSION", ok=(0, 128))
        text = done.stdout.strip()
        return text if done.returncode == 0 and VERSION.fullmatch(text) else self.short()

    def new_versions(self, ref):
        """[(version, sha)] to append to canary's map. Never stops the merge."""
        base = self.merge_into
        try:
            recorded = recorded_at(ref)
        except ValueError as error:
            self.error(base, f"{base}: {MAP_PATH} is damaged, {error}; not recording upstream versions")
            return []
        if not recorded:
            notice(f"{base}: no {MAP_PATH}; not recording upstream versions")
            return []
        try:
            decisions = plan_versions(recorded, f"refs/remotes/upstream/{self.branch}", self.changelog,
                                      current_time(self.now))
        except SiteError as error:
            notice(f"{base}: upstream versions unchanged; can't read the changelog: {error}")
            return []
        except (SyncError, upstream_version.VersionError, ValueError) as error:
            self.error(base, f"{base}: not recording upstream versions: {error}")
            return []
        for decision in decisions:
            say(decision_line(*decision))
        return [(version, sha) for kind, version, sha in decisions if kind == "record"]

    def record_body(self):
        lines = [f"Records upstream versions in `{MAP_PATH}`. The sync squashes this pull request into "
                 f"`{self.merge_into}` itself; if it is still open, GitHub refused that merge and the next "
                 "hourly sync tries again."]
        if self.run_url:
            lines += ["", f"Opened by {self.run_url}"]
        return "\n".join(lines)

    def retire_records(self, keep):
        """Close the sync's other record pull requests and delete their branches; failures only warn."""
        base, owner, prefix = self.merge_into, self.repo.split("/")[0], f"{RECORD_BRANCH}-"
        try:
            for pr in gh(f"repos/{self.repo}/pulls?state=open&base={base}&per_page=100") or []:
                label = (pr.get("head") or {}).get("label", "")
                if (label.startswith(f"{owner}:{prefix}") and label != f"{owner}:{keep}"
                        and (pr.get("user") or {}).get("login") == BOT):
                    gh("-X", "PATCH", f"repos/{self.repo}/pulls/{pr['number']}", "-f", "state=closed")
                    notice(f"{base}: closed the outdated record pull request #{pr['number']}")
            for found in gh(f"repos/{self.repo}/git/matching-refs/heads/{prefix}") or []:
                name = found["ref"].removeprefix("refs/heads/")
                if name != keep:
                    gh("-X", "DELETE", f"repos/{self.repo}/git/refs/heads/{name}")
        except (SyncError, KeyError, TypeError) as error:
            warn(f"{base}: couldn't clear outdated record branches: {error}")

    def record_commit(self, branch, parent, blob, title, text):
        """The record's commit on `branch`, which GitHub makes unless an earlier run already did."""
        found = gh_run(f"repos/{self.repo}/git/ref/heads/{branch}")
        if found.returncode:
            gh("-X", "POST", f"repos/{self.repo}/git/refs", "-f", f"ref=refs/heads/{branch}", "-f", f"sha={parent}")
            tip = parent
        else:
            tip = ((json.loads(found.stdout) or {}).get("object") or {}).get("sha")
        if tip != parent:
            made = gh(f"repos/{self.repo}/commits/{tip}") or {}
            if [p.get("sha") for p in made.get("parents") or []] != [parent]:
                raise SyncError(f"{branch} holds commits the sync didn't make; delete it")
            return tip
        made = gh("-X", "PUT", f"repos/{self.repo}/contents/{MAP_PATH}", "-f", f"branch={branch}",
                  "-f", f"message={title}", "-f", f"content={base64.b64encode(text.encode()).decode()}",
                  "-f", f"sha={blob}")
        commit = ((made or {}).get("commit") or {}).get("sha")
        if not (isinstance(commit, str) and SHA.fullmatch(commit)):
            raise SyncError("GitHub didn't return the commit it made")
        return commit

    def record(self, ref, entries):
        """Land `entries` in `ref`'s map through a pull request GitHub commits and merges; True when they landed."""
        base = self.merge_into
        title = f"chore(upstream): Record upstream {listed(entries)}"
        parent = git("rev-parse", ref).stdout.strip()
        blob = git("rev-parse", f"{parent}:{MAP_PATH}").stdout.strip()
        lines = git("show", blob).stdout.splitlines() + [f"{version} {sha}" for version, sha in entries]
        text = "\n".join(lines) + "\n"
        # A branch per base and content, so the sync never has to move a ref it made.
        branch = f"{RECORD_BRANCH}-{parent[:12]}-{hashlib.sha256(text.encode()).hexdigest()[:8]}"
        self.retire_records(branch)
        try:
            commit = self.record_commit(branch, parent, blob, title, text)
            pr = (self.open_pr(base, f"{self.repo.split('/')[0]}:{branch}")
                  or self.create_pr(branch, base, title, self.record_body()))
            why = self.merge_pr(pr["number"], "squash", title, f"Adds {listed(entries)} to {MAP_PATH}.", commit)
        except SyncError as error:
            why = str(error)
        if why:
            self.error(base, f"{base}: couldn't record upstream {listed(entries)}: {why}")
            return False
        say(f"{base}: recorded upstream {listed(entries)} through pull request #{pr['number']}")
        if gh_run("-X", "DELETE", f"repos/{self.repo}/git/refs/heads/{branch}").returncode:
            notice(f"{base}: couldn't delete the {branch} branch")
        return True

    def check_merge(self, tree):
        """Merge upstream onto `tree` locally; True when it's clean, else its pull request goes to the routine."""
        base = self.merge_into
        ref = f"origin/{base}"
        start = git("rev-parse", "HEAD", cwd=tree).stdout.strip()
        merged = git("-c", "core.hooksPath=/dev/null", "merge", "--no-ff", "--no-edit", "-m", "Trial merge",
                     self.tip, cwd=tree, ok=(0, 1))
        if merged.returncode != 0:
            conflicts = names(git("diff", "-z", "--name-only", "--diff-filter=U", cwd=tree).stdout)
            if not conflicts:
                raise SyncError(f"merge into {base} failed: {(merged.stderr or merged.stdout).strip()}")
            git("merge", "--abort", cwd=tree)
            self.ensure_pr(base, "conflicts", conflicts)
            return False
        result = git("rev-parse", "HEAD", cwd=tree).stdout.strip()
        files = sorted(set(self.review_files(f"{ref}..{self.tip}")) | set(names(
            git("diff", "-z", "--name-only", start, result, "--", *self.paths).stdout)))
        if files:
            self.ensure_pr(base, "workflows", files)
            return False
        return True

    def land(self, base):
        """Have GitHub merge the upstream branch's pull request into `base`, else leave it to the routine."""
        pr = self.upstream_pr(base, "clean", [])
        number = pr["number"]
        if HOLD in label_names(pr):
            notice(f"{base}: pull request #{number} is labeled {HOLD}; not merging it")
            return
        why = self.merge_pr(number, "merge", f"chore(upstream): Merge upstream {self.version()} into {base}",
                            f"Upstream {self.branch} at {self.tip}.", self.tip)
        if why is None:
            say(f"{base}: merged {self.short()} through pull request #{number}")
            return
        if why == MOVED:
            warn(f"{base}: not merging pull request #{number}: {why}; the next hourly sync checks it again")
            return
        warn(f"{base}: GitHub refused to merge pull request #{number}, so the sync routine lands it: {why}")
        self.queue_fire(pr, base, "merge-refused")

    def sync_merge(self):
        base = self.merge_into
        ref = f"origin/{base}"
        entries = self.new_versions(ref)
        # A record to make lands first, and a failed one holds back the sync's own merge.
        recorded = not entries or self.record(ref, entries)
        if self.is_ancestor(self.tip, ref):
            say(f"{base}: up to date")
            return
        scratch = Path(tempfile.mkdtemp(prefix="sync-upstream-"))
        tree = scratch / "tree"
        git("worktree", "add", "-q", "--detach", str(tree), ref)
        try:
            if self.check_merge(tree):
                if recorded:
                    self.land(base)
                else:
                    notice(f"{base}: not merging upstream until its versions are recorded")
        finally:
            git("worktree", "remove", "--force", str(tree), ok=(0, 128))
            shutil.rmtree(scratch, ignore_errors=True)
            git("worktree", "prune", ok=(0, 128))

    def run(self):
        try:
            return self.sync()
        finally:
            self.write_outputs()

    def sync(self):
        try:
            self.fetch()
        except SyncError as error:
            report(str(error))
            return 1
        for branch, step in ((self.branch, self.sync_mirror), (self.merge_into, self.sync_merge)):
            try:
                step()
            except SyncError as error:
                self.error(branch, str(error))
        if self.failed:
            report(f"Not synced: {' '.join(self.failed)}.")
            return 1
        return 0


def versions(opts):
    """Print what a sync would record and the version canary would then have; change nothing."""
    try:
        rev = upstream_version.resolve(opts.canary)
        recorded = recorded_at(rev)
        entries = list(recorded)
        if not recorded:
            notice(f"{opts.canary} has no {MAP_PATH}; a sync would record nothing")
        else:
            try:
                decisions = plan_versions(recorded, upstream_version.resolve(opts.upstream_ref), opts.changelog,
                                          current_time(opts.now))
            except SiteError as error:
                notice(f"upstream versions unchanged; can't read the changelog: {error}")
            else:
                for decision in decisions:
                    print(decision_line(*decision))
                entries += [(version, sha) for kind, version, sha in decisions if kind == "record"]
        print(f"canary would adopt {upstream_version.version_at(rev, entries=entries)[0]}")
    except (ValueError, upstream_version.VersionError) as error:
        report(str(error))
        return 1
    return 0


def listed(entries):
    """"0.61.0", "0.61.0 and 0.62.0", "0.61.0, 0.62.0 and 0.63.0"."""
    *rest, last = [version for version, _ in entries]
    return f"{', '.join(rest)} and {last}" if rest else last


def aware_time(text):
    try:
        value = datetime.datetime.fromisoformat(text)
    except ValueError:
        value = None
    if value is None or value.tzinfo is None:
        raise argparse.ArgumentTypeError("needs an ISO-8601 time with an offset")
    return value


def mark(repo, number, sha):
    path = f"repos/{repo}/pulls/{number}"
    pr = gh(path)
    if pr.get("state") != "open" or (pr.get("user") or {}).get("login") != BOT:
        notice(f"#{number}: not an open sync pull request; no marker written")
        return
    kept = MARKER.sub("", pr.get("body") or "").rstrip()
    marker = f"<!-- sync-routine-fired: {sha} -->"
    gh("-X", "PATCH", path, "-f", "body=" + (f"{kept}\n\n{marker}" if kept else marker))
    say(f"#{number}: marked as fired at {sha[:12]}")


def mark_fired(repo, fired):
    """Record, on each pull request in the `fire` output, the head commit the routine was fired for."""
    try:
        entries = json.loads(fired)
    except ValueError:
        entries = None
    if not isinstance(entries, list) or not all(
            isinstance(e, dict) and type(e.get("number")) is int and e["number"] > 0
            and isinstance(e.get("head_sha"), str) and SHA.fullmatch(e["head_sha"]) for e in entries):
        raise SyncError("--fired must be a JSON list of {number, head_sha}")
    status = 0
    for entry in entries:
        try:
            mark(repo, entry["number"], entry["head_sha"])
        except SyncError as error:
            report(f"#{entry['number']}: {error}")
            status = 1
    return status


def main():
    args = argparse.ArgumentParser()
    commands = args.add_subparsers(dest="command", required=True)
    sync = commands.add_parser("sync")
    sync.add_argument("--repo", required=True)
    sync.add_argument("--upstream-repo", required=True)
    sync.add_argument("--upstream-url", required=True)
    sync.add_argument("--branch", default="main")
    sync.add_argument("--merge-into", default="canary")
    sync.add_argument("--review-path", action="append",
                      help=f"also review changes under PATH, besides {' and '.join(REVIEW_PATHS)}")
    dry = commands.add_parser("versions")
    dry.add_argument("--upstream-ref", required=True)
    dry.add_argument("--canary", default="HEAD")
    for command in (sync, dry):
        command.add_argument("--changelog", default=CHANGELOG, help="URL, or a directory of feed.xml and X.Y.html")
        command.add_argument("--now", type=aware_time)
    marker = commands.add_parser("mark-fired")
    marker.add_argument("--repo", required=True)
    marker.add_argument("--fired", required=True)
    opts = args.parse_args()
    try:
        if opts.command == "versions":
            return versions(opts)
        return Sync(opts).run() if opts.command == "sync" else mark_fired(opts.repo, opts.fired)
    except SyncError as error:
        report(str(error))
        return 1


if __name__ == "__main__":
    sys.exit(main())
