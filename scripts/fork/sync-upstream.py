#!/usr/bin/env python3
"""Sync upstream into the fork: fast-forward main, merge into canary, and open a pull request for what can't be pushed.

usage: python3 -I scripts/fork/sync-upstream.py --repo OWNER/REPO --upstream-repo OWNER/REPO --upstream-url URL [--branch main] [--merge-into canary] [--review-path PATH ...]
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


class Sync:
    def __init__(self, opts):
        self.repo = opts.repo
        self.branch = opts.branch
        self.merge_into = opts.merge_into
        self.paths = opts.review_path or REVIEW_PATHS
        self.head = f"{opts.upstream_repo.split('/')[0]}:{opts.branch}"
        self.upstream_url = opts.upstream_url
        self.failed = []
        self.summary = os.environ.get("GITHUB_STEP_SUMMARY")
        server, repo, run = (os.environ.get(k) for k in ("GITHUB_SERVER_URL", "GITHUB_REPOSITORY", "GITHUB_RUN_ID"))
        self.run_url = f"{server}/{repo}/actions/runs/{run}" if server and repo and run else None
        self.tip = None

    def say(self, line):
        print(line)
        if self.summary:
            with open(self.summary, "a", encoding="utf-8") as f:
                f.write(line + "\n")

    def notice(self, line):
        print(f"::notice::{line}")
        if self.summary:
            with open(self.summary, "a", encoding="utf-8") as f:
                f.write(line + "\n")

    def error(self, branch, message):
        print(f"::error::{message}")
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

    def gh(self, *args):
        done = subprocess.run(["gh", "api", *args], capture_output=True, text=True)
        if done.returncode != 0:
            if "HTTP 403" in done.stderr:
                raise SyncError(f"GitHub refused the pull request call (403); turn on '{PR_SETTING}' "
                                "in Settings > Actions > General.")
            raise SyncError(f"gh api failed: {done.stderr.strip()}")
        return json.loads(done.stdout) if done.stdout.strip() else None

    def body(self, base, reason, files):
        short = self.short()
        lead = {
            "conflicts": f"Merging upstream `{self.branch}` ({short}) into `{base}` conflicts in:",
            "workflows": f"Upstream `{self.branch}` ({short}) changes CI configuration, which the sync can't push:",
            "refused": f"GitHub refused the sync's push of upstream `{self.branch}` ({short}) to `{base}`; "
                       "it changes workflow files.",
        }[reason]
        lines = [lead, ""]
        lines += [f"- `{f.replace('`', chr(39))}`" for f in files[:MAX_LISTED]]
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
        open_prs = self.gh(f"repos/{self.repo}/pulls?state=open&base={base}&head={self.head}")
        if open_prs:
            number = open_prs[0]["number"]
            author = (open_prs[0].get("user") or {}).get("login")
            if author != BOT:
                raise SyncError(f"{base}: pull request #{number} from {self.head} was opened by {author}, "
                                f"not {BOT}; close it so the sync can open its own.")
            if LABEL not in {label["name"] for label in open_prs[0].get("labels", [])}:
                self.label(number)
            self.notice(f"{base}: pull request #{number} is open")
            return
        title = (f"Mirror upstream {self.branch} to {base}" if base == self.branch
                 else f"Sync upstream {self.branch} into {base}")
        made = self.gh("-X", "POST", f"repos/{self.repo}/pulls", "-f", f"head={self.head}", "-f", f"base={base}",
                       "-f", f"title={title}", "-f", f"body={self.body(base, reason, files)}")
        self.label(made["number"])
        self.notice(f"{base}: opened pull request #{made['number']} ({reason})")

    def label(self, number):
        self.gh("-X", "POST", f"repos/{self.repo}/issues/{number}/labels", "-f", f"labels[]={LABEL}")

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
            self.say(f"{self.branch}: up to date")
        elif not self.is_ancestor(mirror, self.tip):
            self.error(self.branch, f"{self.branch} has commits upstream doesn't; reset it to upstream "
                                    f"{self.branch} by hand.")
        elif files := self.review_files(f"{mirror}..{self.tip}"):
            self.ensure_pr(self.branch, "workflows", files)
        else:
            if self.push(self.branch, self.tip):
                self.say(f"{self.branch}: fast-forwarded to {self.short()}")

    def version(self):
        done = git("show", f"{self.tip}:VERSION", ok=(0, 128))
        text = done.stdout.strip()
        return text if done.returncode == 0 and VERSION.fullmatch(text) else self.short()

    def sync_merge(self):
        base = self.merge_into
        ref = f"origin/{base}"
        if self.is_ancestor(self.tip, ref):
            self.say(f"{base}: up to date")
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
                self.say(f"{base}: merged {self.short()}")
        finally:
            git("worktree", "remove", "--force", str(tree), ok=(0, 128))
            shutil.rmtree(scratch, ignore_errors=True)
            git("worktree", "prune", ok=(0, 128))

    def run(self):
        try:
            self.fetch()
        except SyncError as error:
            print(f"::error::{error}")
            return 1
        for branch, step in ((self.branch, self.sync_mirror), (self.merge_into, self.sync_merge)):
            try:
                step()
            except SyncError as error:
                self.error(branch, str(error))
        if self.failed:
            print(f"::error::Not synced: {' '.join(self.failed)}.")
            return 1
        return 0


def main():
    args = argparse.ArgumentParser()
    args.add_argument("--repo", required=True)
    args.add_argument("--upstream-repo", required=True)
    args.add_argument("--upstream-url", required=True)
    args.add_argument("--branch", default="main")
    args.add_argument("--merge-into", default="canary")
    args.add_argument("--review-path", action="append")
    return Sync(args.parse_args()).run()


if __name__ == "__main__":
    sys.exit(main())
