#!/usr/bin/env python3
"""Sync upstream into the fork: fast-forward main, merge into canary, and open a pull request for what can't be pushed.

usage: python3 -I scripts/fork/sync-upstream.py sync --repo OWNER/REPO --upstream-repo OWNER/REPO --upstream-url URL [--branch main] [--merge-into canary] [--review-path PATH ...]
       python3 -I scripts/fork/sync-upstream.py mark-fired --repo OWNER/REPO --fired JSON
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

# GitHub refuses the first; a local composite action runs inside workflows with their tokens, so it gets the same review.
REVIEW_PATHS = [".github/workflows/", ".github/actions/"]
LABEL = "upstream-sync"
HOLD = "sync-hold"
SHA = re.compile(r"[0-9a-f]{40}")
# The pull request body remembers the head commit the sync routine was last fired for.
MARKER = re.compile(r"^<!-- sync-routine-fired: ([0-9a-f]{40}) -->[ \t\r]*$", re.M)
MAX_FIRE_TEXT = 65536
REFUSED = re.compile(r"without\s+`?workflows`?\s+permission")
VERSION = re.compile(r"\d+(\.\d+)+")
MAX_LISTED = 30
BOT = "github-actions[bot]"
PR_SETTING = "Allow GitHub Actions to create and approve pull requests"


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


def report(message):
    print(f"::error::{message}")
    summarize(message)


def gh(*args):
    done = subprocess.run(["gh", "api", *args], capture_output=True, text=True)
    if done.returncode != 0:
        if "HTTP 403" in done.stderr:
            raise SyncError(f"GitHub refused the pull request call (403); turn on '{PR_SETTING}' "
                            "in Settings > Actions > General.")
        raise SyncError(f"gh api failed: {done.stderr.strip()}")
    return json.loads(done.stdout) if done.stdout.strip() else None


def label_names(pr):
    return {label["name"] for label in pr.get("labels", [])}


class Sync:
    def __init__(self, opts):
        self.repo = opts.repo
        self.branch = opts.branch
        self.merge_into = opts.merge_into
        self.paths = REVIEW_PATHS + [p for p in opts.review_path or [] if p not in REVIEW_PATHS]
        self.head = f"{opts.upstream_repo.split('/')[0]}:{opts.branch}"
        self.upstream_url = opts.upstream_url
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
        return "\n".join(lines)

    def ensure_pr(self, base, reason, files):
        """One open pull request per base from the upstream branch; GitHub allows no second one."""
        open_prs = gh(f"repos/{self.repo}/pulls?state=open&base={base}&head={self.head}")
        if open_prs:
            number = open_prs[0]["number"]
            author = (open_prs[0].get("user") or {}).get("login")
            if author != BOT:
                raise SyncError(f"{base}: pull request #{number} from {self.head} was opened by {author}, "
                                f"not {BOT}; close it so the sync can open its own.")
            if LABEL not in label_names(open_prs[0]):
                self.label(number)
            notice(f"{base}: pull request #{number} is open")
            self.queue_fire(open_prs[0], base, reason)
            return
        title = (f"Mirror upstream {self.branch} to {base}" if base == self.branch
                 else f"Sync upstream {self.branch} into {base}")
        # GitHub answers 422 for a head in another organization's fork unless this is a boolean false (-F).
        made = gh("-X", "POST", f"repos/{self.repo}/pulls", "-f", f"head={self.head}", "-f", f"base={base}",
                  "-f", f"title={title}", "-f", f"body={self.body(base, reason, files)}",
                  "-F", "maintainer_can_modify=false")
        self.label(made["number"])
        notice(f"{base}: opened pull request #{made['number']} ({reason})")
        self.queue_fire(made, base, reason)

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

    def push(self, base, source, cwd=None):
        """Push source to base, or open its pull request when GitHub refuses workflow changes."""
        done = git("push", "origin", f"{source}:refs/heads/{base}", cwd=cwd, ok=(0, 1))
        if done.returncode == 0:
            return True
        if REFUSED.search(done.stderr):
            self.ensure_pr(base, "refused", [])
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

    def sync_merge(self):
        base = self.merge_into
        ref = f"origin/{base}"
        if self.is_ancestor(self.tip, ref):
            say(f"{base}: up to date")
            return
        scratch = Path(tempfile.mkdtemp(prefix="sync-upstream-"))
        tree = scratch / "tree"
        git("worktree", "add", "-q", "--detach", str(tree), ref)
        try:
            merged = git("-c", "core.hooksPath=/dev/null", "merge", "--no-ff", "--no-edit", "-m",
                         f"chore(upstream): Merge upstream {self.version()} into {base}", self.tip,
                         cwd=tree, ok=(0, 1))
            if merged.returncode != 0:
                conflicts = names(git("diff", "-z", "--name-only", "--diff-filter=U", cwd=tree).stdout)
                if not conflicts:
                    raise SyncError(f"merge into {base} failed: {(merged.stderr or merged.stdout).strip()}")
                git("merge", "--abort", cwd=tree)
                self.ensure_pr(base, "conflicts", conflicts)
                return
            result = git("rev-parse", "HEAD", cwd=tree).stdout.strip()
            files = sorted(set(self.review_files(f"{ref}..{self.tip}")) | set(names(
                git("diff", "-z", "--name-only", ref, result, "--", *self.paths).stdout)))
            if files:
                self.ensure_pr(base, "workflows", files)
            elif self.push(base, "HEAD", tree):
                say(f"{base}: merged {self.short()}")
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
    marker = commands.add_parser("mark-fired")
    marker.add_argument("--repo", required=True)
    marker.add_argument("--fired", required=True)
    opts = args.parse_args()
    try:
        return Sync(opts).run() if opts.command == "sync" else mark_fired(opts.repo, opts.fired)
    except SyncError as error:
        report(str(error))
        return 1


if __name__ == "__main__":
    sys.exit(main())
