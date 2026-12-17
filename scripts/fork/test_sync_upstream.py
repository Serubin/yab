#!/usr/bin/env python3
"""sync-upstream.py against scratch bare repos, a pre-receive hook that refuses workflow pushes and any push to
canary, a stub gh that merges and commits on origin as GitHub would, and saved or generated changelog pages.

usage: python3 -I scripts/fork/test_sync_upstream.py
"""
import argparse
import contextlib
import datetime
import http.server
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

SCRIPT = Path(__file__).with_name("sync-upstream.py")
REAL_GIT = shutil.which("git")
spec = importlib.util.spec_from_file_location("sync_upstream", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
MAP = module.MAP_PATH
FIXTURES = Path(__file__).with_name("fixtures") / "changelog"
VERSION_SCRIPT = Path(__file__).with_name("upstream-version.py")


def utc(*parts):
    return datetime.datetime(*parts, tzinfo=datetime.timezone.utc)


def fixture_history():
    """[(sha, committer time, VERSION)] of upstream's first-parent line, newest first."""
    lines = (FIXTURES / "upstream-main.txt").read_text().splitlines()
    return [(sha, int(at), version) for sha, at, version in (line.split() for line in lines)]


def fixture_builds():
    builds = {}
    for minor in range(56, 61):
        builds.update(module.page_builds((FIXTURES / f"0.{minor}.html").read_text(), (0, minor)))
    return builds


def feed_of(*minors):
    links = "".join(f"<item><link>https://yetanotherbrowser.com/changelog/{m}</link></item>\n" for m in minors)
    return f"<rss><channel>\n{links}</channel></rss>\n"


def page_of(version, stamp):
    return (f'<html><div class="cl-meta"><span>Build <span><a href="/changelog/nightly/{stamp}">{version}</a>'
            '</span></span></div></html>')


def write_site(directory, *releases):
    """A changelog directory of (version, stamp) releases."""
    directory.mkdir(exist_ok=True)
    minors = [version.rsplit(".", 1)[0] for version, _ in releases]
    (directory / "feed.xml").write_text(feed_of(*minors))
    for minor, (version, stamp) in zip(minors, releases):
        (directory / f"{minor}.html").write_text(page_of(version, stamp))
    return str(directory)

# GitHub's refusals, as a hook: canary's ruleset (or any branch's, with refuse-rules), and a new commit that
# differs from its first parent under .github/workflows/ (or refuse-path). allow-workflows bypasses both.
HOOK = r"""#!/bin/sh
if [ -e "$GIT_DIR/reject-other" ]; then echo 'remote: error: pretend failure' >&2; exit 1; fi
[ -e "$GIT_DIR/allow-workflows" ] && exit 0
zero=0000000000000000000000000000000000000000
refused="$(cat "$GIT_DIR/refuse-path" 2>/dev/null || echo .github/workflows/)"
while read old new ref; do
  [ "$new" = "$zero" ] && continue
  if [ "$ref" = refs/heads/canary ] || [ -e "$GIT_DIR/refuse-rules" ]; then
    printf '%s\n' "remote: error: GH013: Repository rule violations found for $ref." >&2
    exit 1
  fi
  for c in $(git rev-list "$new" --not --all); do
    files="$(git diff --name-only "$c^" "$c" -- "$refused" 2>/dev/null)"
    if [ -n "$files" ]; then
      printf '%s\n' 'remote: error: GH013: refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission' >&2
      exit 1
    fi
  done
done
"""

GH = r"""#!SYS
import base64, json, os, re, subprocess, sys, tempfile
log, state_path = "LOG", "STATE"
git, upstream, origin = "@GIT@", "@UPSTREAM@", "@ORIGIN@"
argv = sys.argv[1:]
with open(log, "a") as f:
    f.write(json.dumps(argv) + "\n")
state = json.load(open(state_path))
args = argv[1:]
method = "GET"
if args[:1] == ["-X"]:
    method, args = args[1], args[2:]
endpoint, rest = args[0], args[1:]
fields = {}
for flag, kv in zip(rest[::2], rest[1::2]):
    key, _, value = kv.partition("=")
    # As gh does: -f is always a string, -F turns true, false, null and integers into JSON values.
    if flag == "-F":
        if value in ("true", "false", "null"):
            value = json.loads(value)
        elif re.fullmatch(r"-?\d+", value):
            value = int(value)
    fields[key] = value
def on_origin(*a, stdin=None, env=None):
    return subprocess.run([git, "--git-dir", origin, *a], capture_output=True, text=True, input=stdin,
                          env=env)
def fail(message, code):
    sys.stderr.write(f"gh: {message} (HTTP {code})\n")
    sys.exit(1)
def branch(name):
    done = on_origin("rev-parse", "--verify", "-q", f"refs/heads/{name}")
    return done.stdout.strip() if done.returncode == 0 else None
def tip():
    return subprocess.run([git, "--git-dir", upstream, "rev-parse", "refs/heads/main"],
                          check=True, capture_output=True, text=True).stdout.strip()
def head_of(pr):
    owner, name = pr["head"]["label"].split(":", 1)
    if owner != "yetanotherbrowser":
        return branch(name)
    # GitHub shares objects across the fork network; here origin fetches them.
    on_origin("fetch", "-q", upstream, "+refs/heads/main:refs/upstream/main")
    return state.get("upstream_head") or tip()
def merged_tree(pr):
    done = on_origin("merge-tree", "--write-tree", f"refs/heads/{pr['base']}", pr["head"]["sha"])
    return done.stdout.split()[0] if done.returncode == 0 else None
# An open pull request's head follows its branch.
for pr in state["prs"]:
    if pr["state"] == "open":
        pr["head"]["sha"] = head_of(pr)
one = re.fullmatch(r".*/pulls/(\d+)", endpoint)
merge = re.fullmatch(r".*/pulls/(\d+)/merge", endpoint)
ref = re.fullmatch(r".*/git/refs/heads/(.+)", endpoint)
one_ref = re.fullmatch(r".*/git/ref/heads/(.+)", endpoint)
matching = re.fullmatch(r".*/git/matching-refs/heads/(.+)", endpoint)
commit = re.fullmatch(r".*/commits/([0-9a-f]{40})", endpoint)
contents = re.fullmatch(r"repos/[^/]+/[^/]+/contents/(.+)", endpoint)
def find(number):
    return next(p for p in state["prs"] if p["number"] == int(number))
def save():
    json.dump(state, open(state_path, "w"))
# Only the upstream branch's pull requests: the sync's own record branch still gets one.
if (state.get("fail_posts") and method == "POST" and endpoint.endswith("/pulls")
        and fields.get("head", "").startswith("yetanotherbrowser:")):
    sys.stderr.write("gh: Resource not accessible by integration (HTTP 403)\n")
    sys.exit(1)
if method == "GET" and "/pulls?" in endpoint:
    query = dict(p.split("=", 1) for p in endpoint.split("?", 1)[1].split("&"))
    print(json.dumps([p for p in state["prs"] if p["base"] == query["base"] and p["state"] == "open"
                      and query.get("head", p["head"]["label"]) == p["head"]["label"]]))
elif method == "GET" and one:
    pr = dict(find(one[1]))
    queued = state.get("mergeable", [])
    pr["mergeable"] = queued.pop(0) if queued else merged_tree(pr) is not None
    pr["mergeable_state"] = "clean" if pr["mergeable"] else "dirty"
    save()
    print(json.dumps(pr))
elif method == "GET" and one_ref:
    if not branch(one_ref[1]):
        fail("Not Found", 404)
    print(json.dumps({"ref": f"refs/heads/{one_ref[1]}", "object": {"sha": branch(one_ref[1])}}))
elif method == "GET" and matching:
    out = on_origin("for-each-ref", "--format=%(refname) %(objectname)", f"refs/heads/{matching[1]}*").stdout
    print(json.dumps([{"ref": r, "object": {"sha": o}} for r, o in (l.split() for l in out.splitlines())]))
elif method == "GET" and commit:
    parents = on_origin("rev-list", "--parents", "-n1", commit[1]).stdout.split()[1:]
    print(json.dumps({"sha": commit[1], "parents": [{"sha": p} for p in parents]}))
elif method == "PUT" and merge:
    pr = find(merge[1])
    how = fields["merge_method"]
    # The sync names its commit's body, so the repo's default message settings never decide it.
    if not fields.get("commit_message"):
        fail("commit_message is required by this stub", 422)
    if how in state.get("refuse_merge", {}):
        fail(state["refuse_merge"][how], 405)
    if pr["state"] != "open":
        fail("Pull Request is not mergeable", 405)
    if fields.get("sha") != pr["head"]["sha"] or state.get("head_moved"):
        fail("Head branch was modified. Review and try the merge again.", 409)
    tree = merged_tree(pr)
    if tree is None:
        fail("Pull Request is not mergeable", 405)
    base = branch(pr["base"])
    parents = ["-p", base] + (["-p", pr["head"]["sha"]] if how == "merge" else [])
    text = fields["commit_title"] + (f"\n\n{fields['commit_message']}" if fields.get("commit_message") else "")
    sha = on_origin("commit-tree", tree, *parents, stdin=text + "\n").stdout.strip()
    on_origin("update-ref", f"refs/heads/{pr['base']}", sha, base)
    pr["state"], pr["merged"] = "closed", True
    state.setdefault("merges", []).append({"number": pr["number"], "method": how, "message": text, "sha": sha})
    save()
    print(json.dumps({"sha": sha, "merged": True, "message": "Pull Request successfully merged"}))
elif method == "PATCH" and one:
    find(one[1]).update(fields)
    save()
    print(json.dumps(find(one[1])))
elif method == "POST" and endpoint.endswith("/git/refs"):
    name = fields["ref"].removeprefix("refs/heads/")
    if branch(name):
        fail("Reference already exists", 422)
    on_origin("update-ref", fields["ref"], fields["sha"])
    print(json.dumps({"ref": fields["ref"], "object": {"sha": fields["sha"]}}))
elif method == "DELETE" and ref:
    if not branch(ref[1]):
        fail("Reference does not exist", 422)
    on_origin("update-ref", "-d", f"refs/heads/{ref[1]}")
    # As GitHub does: deleting a pull request's head branch closes it.
    for pr in state["prs"]:
        if pr["state"] == "open" and pr["head"]["label"] == f"Serubin:{ref[1]}":
            pr["state"] = "closed"
    save()
elif method == "PUT" and contents:
    path, name = contents[1], fields["branch"]
    if state.get("fail_contents"):
        fail("Resource not accessible by integration", 403)
    parent = branch(name)
    if on_origin("rev-parse", f"{parent}:{path}").stdout.strip() != fields["sha"]:
        fail(f"{path} does not match {fields['sha']}", 409)
    blob = on_origin("hash-object", "-w", "--stdin", stdin=base64.b64decode(fields["content"]).decode()).stdout.strip()
    with tempfile.TemporaryDirectory() as scratch:
        env = os.environ | {"GIT_INDEX_FILE": os.path.join(scratch, "index")}
        on_origin("read-tree", parent, env=env)
        on_origin("update-index", "--cacheinfo", f"100644,{blob},{path}", env=env)
        tree = on_origin("write-tree", env=env).stdout.strip()
    sha = on_origin("commit-tree", tree, "-p", parent, stdin=fields["message"] + "\n").stdout.strip()
    on_origin("update-ref", f"refs/heads/{name}", sha, parent)
    print(json.dumps({"commit": {"sha": sha}}))
elif method == "POST" and endpoint.endswith("/pulls"):
    if fields.get("maintainer_can_modify") is not False:
        sys.stderr.write("gh: Fork collab can't be granted by someone without permission (HTTP 422)\n")
        sys.exit(1)
    label = fields["head"] if ":" in fields["head"] else f"Serubin:{fields['head']}"
    pr = {"number": 100 + len(state["prs"]), "base": fields["base"], "state": "open",
          "head": {"label": label}, "title": fields["title"], "body": fields["body"], "labels": [],
          "user": {"login": "github-actions[bot]"}}
    pr["head"]["sha"] = head_of(pr)
    state["prs"].append(pr)
    save()
    print(json.dumps(pr))
elif method == "POST" and endpoint.endswith("/labels"):
    number = int(endpoint.split("/")[-2])
    for pr in state["prs"]:
        if pr["number"] == number:
            pr["labels"].append({"name": fields["labels[]"]})
    save()
    print("[]")
else:
    sys.stderr.write("stub gh: unexpected " + json.dumps(argv) + "\n")
    sys.exit(2)
"""

SHIM = """#!/bin/sh
printf '%s\\n' "$*" >> "LOG"
exec REAL "$@"
"""


class Scratch:
    """upstream.git and origin.git (with the hook), an upstream working clone, and the Actions checkout."""

    def __init__(self, test):
        tmp = tempfile.TemporaryDirectory()
        test.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "GITHUB_"))} | {
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
        self.upstream_git = self.root / "upstream.git"
        self.origin_git = self.root / "origin.git"
        self.up = self.root / "up"
        self.fork = self.root / "fork"
        self.checkout = self.root / "checkout"
        for bare in (self.upstream_git, self.origin_git):
            self.git("init", "-q", "--bare", "-b", "main", str(bare))
        self.git("clone", "-q", str(self.upstream_git), str(self.up))
        self.git("checkout", "-q", "-b", "main", cwd=self.up)
        self.write(self.up, "VERSION", "0.1.0\n")
        self.write(self.up, "Sources/a.txt", "one\n")
        self.write(self.up, ".github/workflows/ci.yml", "name: ci\n")
        self.commit(self.up, "root")
        self.git("push", "-q", "origin", "main", cwd=self.up)
        self.git("clone", "-q", str(self.origin_git), str(self.fork))
        self.git("fetch", "-q", str(self.upstream_git), "main:refs/heads/seed", cwd=self.fork)
        self.git("push", "-q", "origin", "seed:refs/heads/main", "seed:refs/heads/canary", cwd=self.fork)
        self.git("branch", "-D", "seed", cwd=self.fork)
        self.git("fetch", "-q", "origin", cwd=self.fork)
        self.git("checkout", "-q", "-b", "canary", "origin/canary", cwd=self.fork)
        self.write(self.fork, "fork.txt", "fork only\n")
        self.commit(self.fork, "fork change")
        self.git("push", "-q", "origin", "canary", cwd=self.fork)
        hook = self.origin_git / "hooks" / "pre-receive"
        hook.write_text(HOOK)
        hook.chmod(hook.stat().st_mode | stat.S_IXUSR)
        self.git("clone", "-q", str(self.origin_git), str(self.checkout))
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.gh_log, self.git_log = self.root / "gh.jsonl", self.root / "git.log"
        self.state = self.root / "gh-state.json"
        self.summary, self.output = self.root / "summary.md", self.root / "output.txt"
        self.env |= {"GITHUB_STEP_SUMMARY": str(self.summary), "GITHUB_OUTPUT": str(self.output)}
        self.set_state({"prs": [], "fail_posts": False})
        gh = self.bin / "gh"
        gh.write_text(GH.replace("#!SYS", f"#!{sys.executable}").replace("LOG", str(self.gh_log))
                      .replace("STATE", str(self.state)).replace("@GIT@", REAL_GIT)
                      .replace("@UPSTREAM@", str(self.upstream_git)).replace("@ORIGIN@", str(self.origin_git)))
        shim = self.bin / "git"
        shim.write_text(SHIM.replace("LOG", str(self.git_log)).replace("REAL", REAL_GIT))
        for tool in (gh, shim):
            tool.chmod(tool.stat().st_mode | stat.S_IXUSR)

    def git(self, *args, cwd=None):
        return subprocess.run([REAL_GIT, *args], cwd=cwd, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def write(self, repo, path, text):
        file = Path(repo, path)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        self.git("add", path, cwd=repo)

    def commit(self, repo, message):
        self.git("commit", "-q", "-m", message, cwd=repo)
        return self.git("rev-parse", "HEAD", cwd=repo)

    def upstream(self, path, text, message=None):
        """A commit on upstream main."""
        self.write(self.up, path, text)
        sha = self.commit(self.up, message or path)
        self.git("push", "-q", "origin", "main", cwd=self.up)
        return sha

    def on_origin(self, branch, path, text):
        """A commit pushed straight to origin, past the hook."""
        self.git("fetch", "-q", "origin", cwd=self.fork)
        self.git("checkout", "-q", "-B", branch, f"origin/{branch}", cwd=self.fork)
        self.write(self.fork, path, text)
        sha = self.commit(self.fork, path)
        (self.origin_git / "allow-workflows").touch()
        self.git("push", "-q", "origin", branch, cwd=self.fork)
        (self.origin_git / "allow-workflows").unlink()
        return sha

    def set_state(self, state):
        self.state.write_text(json.dumps(state))

    def pr(self, base, number, labels=("upstream-sync",), author="github-actions[bot]", body="", state="open"):
        return {"number": number, "base": base, "state": state,
                "head": {"label": "yetanotherbrowser:main", "sha": self.upstream_tip()}, "body": body,
                "user": {"login": author}, "labels": [{"name": name} for name in labels]}

    def script(self, *args):
        env = self.env | {"PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}"}
        return subprocess.run([sys.executable, "-I", str(SCRIPT), *args],
                              cwd=self.checkout, env=env, capture_output=True, text=True)

    def sync(self, *extra):
        self.output.unlink(missing_ok=True)
        return self.script("sync", "--repo", "Serubin/yab", "--upstream-repo", "yetanotherbrowser/yab",
                           "--upstream-url", str(self.upstream_git), "--branch", "main",
                           "--merge-into", "canary", *extra)

    def mark(self, fired):
        return self.script("mark-fired", "--repo", "Serubin/yab", "--fired", fired)

    def outputs(self):
        return dict(line.split("=", 1) for line in self.output.read_text().splitlines())

    def fired(self):
        return json.loads(self.outputs()["fire"])

    def ref(self, branch):
        return self.git("rev-parse", f"refs/heads/{branch}", cwd=self.origin_git)

    def upstream_tip(self):
        return self.git("rev-parse", "refs/heads/main", cwd=self.upstream_git)

    def calls(self):
        return [json.loads(line) for line in self.gh_log.read_text().splitlines()] if self.gh_log.exists() else []

    def posts(self):
        return [c for c in self.calls() if c[1:3] == ["-X", "POST"] and c[3].endswith("/pulls")]

    def patches(self):
        return [c for c in self.calls() if c[1:3] == ["-X", "PATCH"]]

    def label_calls(self):
        return [c[3] for c in self.calls() if len(c) > 3 and c[3].endswith("/labels")]

    def prs(self):
        return json.loads(self.state.read_text())["prs"]

    def merges(self):
        return json.loads(self.state.read_text()).get("merges", [])

    def merge_calls(self):
        return [c for c in self.calls() if c[1:3] == ["-X", "PUT"] and c[3].endswith("/merge")]

    def canary_pushes(self):
        lines = self.git_log.read_text().splitlines() if self.git_log.exists() else []
        return [line for line in lines if line.startswith("push ") and "canary" in line]


class SyncUpstreamTest(unittest.TestCase):
    def setUp(self):
        self.s = Scratch(self)

    def ok(self, done):
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_up_to_date_does_nothing(self):
        before = (self.s.ref("main"), self.s.ref("canary"))
        done = self.s.sync()
        self.ok(done)
        self.assertEqual((self.s.ref("main"), self.s.ref("canary")), before)
        self.assertEqual(self.s.calls(), [])
        self.assertIn("main: up to date", done.stdout)
        self.assertIn("canary: up to date", done.stdout)

    def test_main_fast_forwards(self):
        tip = self.s.upstream("Sources/a.txt", "two\n")
        done = self.s.sync()
        self.ok(done)
        self.assertEqual(self.s.ref("main"), tip)
        self.assertEqual([p for p in self.s.prs() if p["base"] == "main"], [])

    def test_main_push_refused_by_rules_opens_pr(self):
        before = self.s.ref("main")
        (self.s.origin_git / "refuse-rules").touch()
        self.s.upstream("Sources/a.txt", "two\n")
        self.ok(self.s.sync())
        self.assertEqual(self.s.ref("main"), before)
        main_pr, = [p for p in self.s.prs() if p["base"] == "main"]
        self.assertIn("The rules on `main` refused", main_pr["body"])
        self.assertIn("fast-forward", main_pr["body"])
        self.assertEqual([l["name"] for l in main_pr["labels"]], ["upstream-sync"])
        self.assertIn(f"#{main_pr['number']}: base main", json.loads(self.s.outputs()["fire_body"])["text"])
        self.assertIn("reason: rules", json.loads(self.s.outputs()["fire_body"])["text"])

    def test_main_workflow_change_opens_pr(self):
        before = self.s.ref("main")
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.s.upstream("Sources/a.txt", "two\n")
        done = self.s.sync()
        self.ok(done)
        self.assertEqual(self.s.ref("main"), before)
        main_prs = [p for p in self.s.prs() if p["base"] == "main"]
        self.assertEqual(len(main_prs), 1)
        self.assertEqual(main_prs[0]["head"]["label"], "yetanotherbrowser:main")
        self.assertEqual(main_prs[0]["title"], "Mirror upstream main to main")
        self.assertIn("`.github/workflows/ci.yml`", main_prs[0]["body"])
        self.assertIn("fast-forward", main_prs[0]["body"])
        self.assertEqual([l["name"] for l in main_prs[0]["labels"]], ["upstream-sync"])
        get = [c for c in self.s.calls() if c[1].startswith("repos/Serubin/yab/pulls?") and "base=main" in c[1]]
        self.assertIn("head=yetanotherbrowser:main", get[0][1])

    def test_merge_commit_in_upstream_range_counts(self):
        before = self.s.ref("main")
        self.s.git("checkout", "-q", "-b", "side", cwd=self.s.up)
        self.s.write(self.s.up, ".github/workflows/ci.yml", "name: side\n")
        self.s.commit(self.s.up, "side")
        self.s.git("checkout", "-q", "main", cwd=self.s.up)
        self.s.write(self.s.up, "Sources/a.txt", "two\n")
        self.s.commit(self.s.up, "main work")
        self.s.git("merge", "-q", "--no-ff", "-m", "merge side", "side", cwd=self.s.up)
        self.s.git("push", "-q", "origin", "main", cwd=self.s.up)
        self.ok(self.s.sync())
        self.assertEqual(self.s.ref("main"), before)
        self.assertEqual(len([p for p in self.s.prs() if p["base"] == "main"]), 1)

    def test_open_pull_requests_are_reused(self):
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.s.set_state({"prs": [self.s.pr("main", 7), self.s.pr("canary", 8)]})
        self.ok(self.s.sync())
        self.assertEqual(self.s.posts(), [])
        self.assertEqual(self.s.label_calls(), [])
        self.assertEqual(len(self.s.prs()), 2)

    def test_open_pull_request_missing_label_gets_it(self):
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.s.set_state({"prs": [self.s.pr("main", 7, labels=()), self.s.pr("canary", 8, labels=())]})
        self.ok(self.s.sync())
        self.assertEqual(self.s.posts(), [])
        self.assertEqual(sorted(self.s.label_calls()),
                         ["repos/Serubin/yab/issues/7/labels", "repos/Serubin/yab/issues/8/labels"])

    def test_pull_request_from_someone_else_is_not_adopted(self):
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.s.set_state({"prs": [self.s.pr("main", 7, labels=(), author="stranger"),
                                  self.s.pr("canary", 8)]})
        done = self.s.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("pull request #7", done.stdout)
        self.assertIn("stranger", done.stdout)
        self.assertEqual(self.s.posts(), [])
        self.assertEqual(self.s.label_calls(), [])
        self.assertEqual(self.s.prs()[0]["labels"], [])
        self.assertEqual([p["number"] for p in self.s.fired()], [8])

    def test_diverged_main_is_an_error_and_canary_still_syncs(self):
        self.s.on_origin("main", "mirror-only.txt", "x\n")
        self.s.upstream("Sources/a.txt", "two\n")
        done = self.s.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("reset it to upstream main by hand", done.stdout)
        summary = self.s.summary.read_text()
        self.assertIn("reset it to upstream main by hand", summary)
        self.assertIn("Not synced: main", summary)
        self.assertNotIn("::error::", summary)
        self.assertEqual([p for p in self.s.prs() if p["base"] == "main"], [])
        parents = self.s.git("rev-list", "--parents", "-n1", "refs/heads/canary", cwd=self.s.origin_git).split()
        self.assertEqual(len(parents), 3)

    def test_canary_clean_merge_lands_through_a_pull_request_github_merges(self):
        self.s.upstream("VERSION", "0.2.0\n")
        tip = self.s.upstream_tip()
        before = self.s.ref("canary")
        done = self.s.sync()
        self.ok(done)
        parents = self.s.git("rev-list", "--parents", "-n1", "refs/heads/canary", cwd=self.s.origin_git).split()
        self.assertEqual(parents[1:], [before, tip])
        message = self.s.git("log", "-1", "--format=%B", "refs/heads/canary", cwd=self.s.origin_git)
        self.assertEqual(message, f"chore(upstream): Merge upstream 0.2.0 into canary\n\nUpstream main at {tip}.")
        pr, = self.s.prs()
        self.assertEqual((pr["base"], pr["head"]["label"], pr["state"]), ("canary", "yetanotherbrowser:main", "closed"))
        self.assertEqual([l["name"] for l in pr["labels"]], ["upstream-sync"])
        self.assertIn("merges cleanly", pr["body"])
        call, = self.s.merge_calls()
        for field in ("merge_method=merge", f"sha={tip}", f"commit_message=Upstream main at {tip}."):
            self.assertIn(("-f", field), list(zip(call, call[1:])))
        self.assertEqual(self.s.canary_pushes(), [])
        self.assertEqual(self.s.fired(), [])
        self.assertIn(f"canary: merged {tip[:7]}", done.stdout)

    def test_a_refused_merge_goes_to_the_routine(self):
        for name, state in (("rules", {"refuse_merge": {"merge": "Repository rule violations found"}}),
                            ("unmergeable", {"mergeable": [False]})):
            with self.subTest(name):
                self.setUp()
                before = self.s.ref("canary")
                tip = self.s.upstream("Sources/a.txt", "two\n")
                self.s.set_state({"prs": []} | state)
                done = self.s.sync()
                self.ok(done)
                self.assertEqual(self.s.ref("canary"), before)
                self.assertEqual(self.s.ref("main"), tip)
                pr, = self.s.prs()
                self.assertEqual((pr["base"], pr["state"]), ("canary", "open"))
                self.assertEqual([l["name"] for l in pr["labels"]], ["upstream-sync"])
                self.assertEqual(self.s.fired(), [{"number": pr["number"], "base": "canary", "head_sha": tip}])
                self.assertIn("reason: merge-refused", json.loads(self.s.outputs()["fire_body"])["text"])
                self.assertIn("::warning::canary: GitHub refused to merge", done.stdout)
                self.assertEqual(self.s.canary_pushes(), [])
                if name == "unmergeable":
                    self.assertEqual(self.s.merge_calls(), [])

    def test_a_moved_upstream_waits_for_the_next_run(self):
        for name, state in (("seen before merging", {"upstream_head": "e" * 40}),
                            ("refused by github", {"head_moved": True})):
            with self.subTest(name):
                self.setUp()
                before = self.s.ref("canary")
                self.s.upstream("Sources/a.txt", "two\n")
                self.s.set_state({"prs": []} | state)
                done = self.s.sync()
                self.ok(done)
                self.assertEqual(self.s.ref("canary"), before)
                self.assertEqual(self.s.fired(), [])
                self.assertEqual(self.s.prs()[0]["state"], "open")
                self.assertIn("head moved after the sync checked it; the next hourly sync", done.stdout)
                self.assertEqual(len(self.s.merge_calls()), 0 if "upstream_head" in state else 1)

    def test_an_open_sync_pull_request_is_merged_once_it_is_clean(self):
        tip = self.s.upstream("Sources/a.txt", "two\n")
        self.s.set_state({"prs": [self.s.pr("canary", 8, body="conflicts in")]})
        self.ok(self.s.sync())
        self.assertEqual(self.s.posts(), [])
        self.assertEqual(self.s.prs()[0]["state"], "closed")
        self.assertIn("merges cleanly", self.s.prs()[0]["body"])
        self.assertIn("<!-- sync-reason: clean -->", self.s.prs()[0]["body"])
        self.assertEqual(self.s.git("rev-parse", "refs/heads/canary^2", cwd=self.s.origin_git), tip)

    def test_a_held_pull_request_is_not_merged(self):
        before = self.s.ref("canary")
        self.s.upstream("Sources/a.txt", "two\n")
        self.s.set_state({"prs": [self.s.pr("canary", 8, labels=("upstream-sync", "sync-hold"))]})
        done = self.s.sync()
        self.ok(done)
        self.assertEqual(self.s.ref("canary"), before)
        self.assertEqual(self.s.merge_calls(), [])
        self.assertEqual(self.s.fired(), [])
        self.assertIn("labeled sync-hold; not merging it", done.stdout)

    def test_a_strangers_pull_request_is_not_merged(self):
        before = self.s.ref("canary")
        self.s.upstream("Sources/a.txt", "two\n")
        self.s.set_state({"prs": [self.s.pr("canary", 8, author="stranger")]})
        done = self.s.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("opened by stranger", done.stdout)
        self.assertEqual(self.s.ref("canary"), before)
        self.assertEqual(self.s.merge_calls(), [])

    def test_missing_version_falls_back_to_the_sha(self):
        self.s.git("rm", "-q", "VERSION", cwd=self.s.up)
        self.s.commit(self.s.up, "drop VERSION")
        self.s.git("push", "-q", "origin", "main", cwd=self.s.up)
        self.ok(self.s.sync())
        short = self.s.git("rev-parse", "--short", self.s.upstream_tip(), cwd=self.s.upstream_git)
        subject = self.s.git("log", "-1", "--format=%s", "refs/heads/canary", cwd=self.s.origin_git)
        self.assertEqual(subject, f"chore(upstream): Merge upstream {short} into canary")

    def test_canary_merge_with_workflow_change_opens_pr(self):
        before = self.s.ref("canary")
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.ok(self.s.sync())
        self.assertEqual(self.s.ref("canary"), before)
        self.assertEqual(self.s.merge_calls(), [])
        canary_prs = [p for p in self.s.prs() if p["base"] == "canary"]
        self.assertEqual(len(canary_prs), 1)
        self.assertEqual(canary_prs[0]["title"], "Sync upstream main into canary")
        self.assertIn("merge commit", canary_prs[0]["body"])
        self.assertIn("never squash", canary_prs[0]["body"])

    def test_canary_conflict_opens_pr_listing_files_and_leaves_no_worktree(self):
        self.s.on_origin("canary", "Sources/a.txt", "fork edit\n")
        before = self.s.ref("canary")
        self.s.upstream("Sources/a.txt", "upstream edit\n")
        self.ok(self.s.sync())
        self.assertEqual(self.s.ref("canary"), before)
        canary_prs = [p for p in self.s.prs() if p["base"] == "canary"]
        self.assertEqual(len(canary_prs), 1)
        self.assertIn("conflicts in", canary_prs[0]["body"])
        self.assertIn("`Sources/a.txt`", canary_prs[0]["body"])
        self.assertEqual(self.s.git("worktree", "list", "--porcelain", cwd=self.s.checkout).count("worktree "), 1)
        self.assertEqual(self.s.git("status", "--porcelain", cwd=self.s.checkout), "")

    def test_workflow_change_already_in_canary_is_not_a_reason(self):
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.s.git("fetch", "-q", str(self.s.upstream_git), "main", cwd=self.s.fork)
        self.s.git("checkout", "-q", "-B", "canary", "origin/canary", cwd=self.s.fork)
        self.s.git("merge", "-q", "--no-edit", "FETCH_HEAD", cwd=self.s.fork)
        (self.s.origin_git / "allow-workflows").touch()
        self.s.git("push", "-q", "origin", "canary", cwd=self.s.fork)
        (self.s.origin_git / "allow-workflows").unlink()
        tip = self.s.upstream("Sources/a.txt", "two\n")
        before = self.s.ref("canary")
        self.ok(self.s.sync())
        self.assertNotEqual(self.s.ref("canary"), before)
        self.assertEqual(self.s.git("rev-parse", "refs/heads/canary^2", cwd=self.s.origin_git), tip)
        canary_pr, = [p for p in self.s.prs() if p["base"] == "canary"]
        self.assertEqual(canary_pr["state"], "closed")
        self.assertIn("merges cleanly", canary_pr["body"])

    def test_main_push_refused_for_workflows_falls_back_to_pr(self):
        before = self.s.ref("main")
        (self.s.origin_git / "refuse-path").write_text("Sources/\n")
        tip = self.s.upstream("Sources/a.txt", "two\n")
        self.ok(self.s.sync())
        self.assertEqual(self.s.ref("main"), before)
        main_pr, = [p for p in self.s.prs() if p["base"] == "main"]
        self.assertIn("GitHub refused", main_pr["body"])
        # Canary takes no push, so only main's refusal applies.
        self.assertEqual(self.s.git("rev-parse", "refs/heads/canary^2", cwd=self.s.origin_git), tip)

    def test_review_path_adds_to_the_defaults(self):
        self.s.upstream("docs/x.md", "x\n")
        self.ok(self.s.sync("--review-path", "docs/"))
        main_pr = next(p for p in self.s.prs() if p["base"] == "main")
        self.assertIn("`docs/x.md`", main_pr["body"])
        self.s.set_state({"prs": [], "fail_posts": False})
        before = self.s.ref("main")
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.ok(self.s.sync("--review-path", "docs/"))
        self.assertEqual(self.s.ref("main"), before)
        main_pr = next(p for p in self.s.prs() if p["base"] == "main")
        self.assertIn("`.github/workflows/ci.yml`", main_pr["body"])

    def test_other_push_rejection_is_an_error(self):
        self.s.upstream("Sources/a.txt", "two\n")
        (self.s.origin_git / "reject-other").touch()
        done = self.s.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("pretend failure", done.stdout)
        self.assertEqual([p for p in self.s.prs() if p["base"] == "main"], [])

    def test_gh_403_names_the_setting(self):
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.s.set_state({"prs": [], "fail_posts": True})
        done = self.s.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("Allow GitHub Actions to create and approve pull requests", done.stdout)

    def test_both_pull_requests_in_one_run(self):
        self.s.on_origin("canary", "Sources/a.txt", "fork edit\n")
        self.s.upstream("Sources/a.txt", "upstream edit\n")
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.ok(self.s.sync())
        self.assertEqual(sorted(p["base"] for p in self.s.prs()), ["canary", "main"])
        self.assertEqual(len(self.s.posts()), 2)

    def test_upstream_fetch_drops_the_extraheader(self):
        self.s.upstream("Sources/a.txt", "two\n")
        self.ok(self.s.sync())
        fetches = [l for l in self.s.git_log.read_text().splitlines()
                   if "fetch" in l and str(self.s.upstream_git) in l]
        self.assertTrue(fetches)
        for line in fetches:
            self.assertTrue(line.startswith("-c http.https://github.com/.extraheader= fetch"), line)

    def test_running_twice_opens_one_pull_request_per_base(self):
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.ok(self.s.sync())
        self.ok(self.s.sync())
        self.assertEqual(len(self.s.posts()), 2)

    def test_pull_request_post_disables_maintainer_edits(self):
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.ok(self.s.sync())
        self.assertTrue(self.s.posts())
        for call in self.s.posts():
            self.assertIn(("-F", "maintainer_can_modify=false"), list(zip(call, call[1:])))

    def test_stub_rejects_pull_request_without_maintainer_flag(self):
        base = [str(self.s.bin / "gh"), "api", "-X", "POST", "repos/Serubin/yab/pulls",
                "-f", "head=yetanotherbrowser:main", "-f", "base=main", "-f", "title=t", "-f", "body=b"]
        for extra in ([], ["-f", "maintainer_can_modify=false"], ["-F", "maintainer_can_modify=true"]):
            done = subprocess.run(base + extra, env=self.s.env, capture_output=True, text=True)
            self.assertNotEqual(done.returncode, 0, extra)
            self.assertIn("HTTP 422", done.stderr)
        self.assertEqual(self.s.prs(), [])


# Far enough ahead that the scratch repos' own commits, made now, are older than every build.
RELEASES = [("0.60.0", "208912312300"), ("0.61.0", "209001020000"), ("0.62.0", "209001040000"),
            ("0.63.0", "209001060000")]
LATER = "2090-02-01T00:00:00Z"


class VersionMapSyncTest(unittest.TestCase):
    """Canary carries a map ending at 0.60.0; upstream then releases."""

    def setUp(self):
        self.s = Scratch(self)
        self.base = self.s.upstream_tip()
        self.s.on_origin("canary", MAP, f"0.60.0 {self.base}\n")
        self.site = write_site(self.s.root / "site", *RELEASES)

    def ok(self, done):
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def upstream_at(self, when, path, text):
        with mock.patch.dict(self.s.env, {"GIT_COMMITTER_DATE": when}):
            return self.s.upstream(path, text)

    def three_releases(self):
        """One upstream commit under each release's build."""
        return [self.upstream_at(f"2090-01-0{day}T00:00:00Z", "Sources/a.txt", f"{day}\n") for day in (1, 3, 5)]

    def sync(self, *extra):
        return self.s.sync("--changelog", self.site, "--now", LATER, *extra)

    def canary_map(self):
        return self.s.git("show", f"refs/heads/canary:{MAP}", cwd=self.s.origin_git).splitlines()

    def expected_map(self, shas):
        return [f"0.60.0 {self.base}"] + [f"0.{61 + i}.0 {sha}" for i, sha in enumerate(shas)]

    def version(self, rev):
        done = subprocess.run([sys.executable, "-I", str(VERSION_SCRIPT), "--commit", rev], cwd=self.s.origin_git,
                              env=self.s.env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def parents(self, rev):
        return self.s.git("rev-list", "--parents", "-n1", rev, cwd=self.s.origin_git).split()[1:]

    def record_prs(self):
        return [p for p in self.s.prs() if p["head"]["label"].startswith("Serubin:sync/upstream-versions-")]

    def record_branch(self):
        return self.s.git("for-each-ref", "refs/heads/sync/", cwd=self.s.origin_git)

    def contents_calls(self):
        return [c for c in self.s.calls() if c[1:3] == ["-X", "PUT"] and "/contents/" in c[3]]

    def test_three_releases_during_an_outage_then_one_merge(self):
        self.s.on_origin("canary", "Sources/a.txt", "fork edit\n")
        before = self.s.ref("canary")
        shas = self.three_releases()
        done = self.sync()
        self.ok(done)
        upstream_pr, = [p for p in self.s.prs() if p["head"]["label"] == "yetanotherbrowser:main"]
        self.assertEqual((upstream_pr["base"], upstream_pr["state"]), ("canary", "open"))
        self.assertIn("conflicts in", upstream_pr["body"])
        self.assertEqual(self.canary_map(), self.expected_map(shas))
        self.assertEqual(self.parents("refs/heads/canary"), [before])
        self.assertEqual(self.s.git("log", "-1", "--format=%s", "refs/heads/canary", cwd=self.s.origin_git),
                         "chore(upstream): Record upstream 0.61.0, 0.62.0 and 0.63.0")
        self.assertEqual(self.version("refs/heads/canary"), "0.60.0")

        mapped = self.s.ref("canary")
        self.upstream_at("2090-01-07T00:00:00Z", "Sources/a.txt", "fork edit\n")
        self.ok(self.sync())
        self.assertEqual(self.s.canary_pushes(), [])
        self.assertEqual(self.parents("refs/heads/canary"), [mapped, self.s.upstream_tip()])
        self.assertEqual([m["method"] for m in self.s.merges()], ["squash", "merge"])
        self.assertEqual(self.version("refs/heads/canary"), "0.63.0")

        # A merge that stops at 0.61.0's commit has 0.61.0 and nothing newer.
        self.s.git("fetch", "-q", "origin", cwd=self.s.fork)
        self.s.git("checkout", "-q", "-B", "partial", mapped, cwd=self.s.fork)
        self.s.git("fetch", "-q", str(self.s.upstream_git), "main", cwd=self.s.fork)
        self.s.git("merge", "-q", "--no-edit", "-X", "ours", shas[0], cwd=self.s.fork)
        out = subprocess.run([sys.executable, "-I", str(VERSION_SCRIPT)], cwd=self.s.fork, env=self.s.env,
                             capture_output=True, text=True)
        self.assertEqual(out.stdout, "0.61.0\n", out.stderr)

    def test_a_clean_merge_lands_the_record_then_the_merge(self):
        before = self.s.ref("canary")
        shas = self.three_releases()
        done = self.sync()
        self.ok(done)
        self.assertEqual(self.s.canary_pushes(), [])
        record, upstream = self.parents("refs/heads/canary")
        self.assertEqual((upstream, self.parents(record)), (shas[-1], [before]))
        self.assertEqual(self.canary_map(), self.expected_map(shas))
        self.assertIn("canary: recorded upstream 0.61.0, 0.62.0 and 0.63.0", done.stdout)
        self.assertEqual(self.s.git("worktree", "list", "--porcelain", cwd=self.s.checkout).count("worktree "), 1)
        squash, merge = self.s.merges()
        self.assertEqual((squash["method"], squash["message"], squash["sha"]),
                         ("squash", "chore(upstream): Record upstream 0.61.0, 0.62.0 and 0.63.0\n\n"
                                    f"Adds 0.61.0, 0.62.0 and 0.63.0 to {MAP}.", record))
        self.assertEqual(merge["method"], "merge")
        pr, = self.record_prs()
        self.assertEqual((pr["base"], pr["state"], pr["labels"]), ("canary", "closed", []))
        self.assertEqual(self.record_branch(), "")
        put, = self.contents_calls()
        self.assertRegex(" ".join(put), rf" -f branch=sync/upstream-versions-{before[:12]}-[0-9a-f]{{8}} ")

    def test_the_record_is_made_once(self):
        shas = self.three_releases()
        self.ok(self.sync())
        self.ok(self.sync())
        self.assertEqual(len(self.contents_calls()), 1)
        self.assertEqual(len(self.record_prs()), 1)
        self.assertEqual(self.canary_map(), self.expected_map(shas))

    def test_a_refused_record_is_an_error_and_holds_back_the_merge(self):
        before = self.s.ref("canary")
        shas = self.three_releases()
        self.s.set_state({"prs": [], "refuse_merge": {"squash": "Repository rule violations found"}})
        done = self.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("canary: couldn't record upstream 0.61.0, 0.62.0 and 0.63.0: gh: Repository rule violations",
                      done.stdout)
        self.assertIn("not merging upstream until its versions are recorded", done.stdout)
        self.assertEqual(self.s.ref("canary"), before)
        self.assertEqual(self.s.merge_calls()[-1][4:6], ["-f", "merge_method=squash"])
        self.assertEqual(self.s.fired(), [])
        self.assertEqual(self.s.canary_pushes(), [])

        # The next run lands the same commit through the same pull request.
        state = json.loads(self.s.state.read_text())
        self.s.set_state(state | {"refuse_merge": {}})
        self.ok(self.sync())
        self.assertEqual(len(self.record_prs()), 1)
        self.assertEqual(len(self.contents_calls()), 1)
        self.assertEqual(self.canary_map(), self.expected_map(shas))
        self.assertEqual(self.s.git("rev-parse", "refs/heads/canary^2", cwd=self.s.origin_git), shas[-1])
        self.assertEqual(self.record_branch(), "")

    def test_a_record_for_an_older_canary_is_retired_not_moved(self):
        shas = self.three_releases()
        self.s.set_state({"prs": [], "refuse_merge": {"squash": "Repository rule violations found"}})
        self.assertEqual(self.sync().returncode, 1)
        stale, = self.record_prs()
        self.s.on_origin("canary", ".github/workflows/fork.yml", "name: fork\n")
        state = json.loads(self.s.state.read_text())
        self.s.set_state(state | {"refuse_merge": {}})
        done = self.sync()
        self.ok(done)
        self.assertIn(f"closed the outdated record pull request #{stale['number']}", done.stdout)
        old, new = self.record_prs()
        self.assertEqual((old["state"], new["state"]), ("closed", "closed"))
        self.assertNotIn("merged", old)
        self.assertNotEqual(old["head"]["label"], new["head"]["label"])
        self.assertEqual(self.record_branch(), "")
        self.assertEqual(self.canary_map(), self.expected_map(shas))
        self.assertEqual([c for c in self.s.calls() if c[1:3] == ["-X", "PATCH"] and "/git/" in c[3]], [])

    def test_a_failed_commit_is_an_error(self):
        self.three_releases()
        self.s.set_state({"prs": [], "fail_contents": True})
        done = self.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("couldn't record upstream", done.stdout)
        self.assertIn(f"gh api PUT repos/Serubin/yab/contents/{MAP} failed", done.stdout)
        self.assertNotIn("Allow GitHub Actions", done.stdout)
        self.assertEqual(self.canary_map(), self.expected_map([]))

    def test_a_version_bump_is_recorded_at_once(self):
        bump = self.upstream_at("2090-01-01T00:00:00Z", "VERSION", "0.61.0\n")
        self.upstream_at("2090-01-01T01:00:00Z", "Sources/a.txt", "1\n")
        # 0.61.0's build isn't three hours old yet.
        self.ok(self.s.sync("--changelog", self.site, "--now", "2090-01-02T09:00:00Z"))
        self.assertEqual(self.canary_map(), self.expected_map([bump]))

    def test_a_later_sync_commit_leaves_a_recorded_version_alone(self):
        self.site = write_site(self.s.root / "one", RELEASES[1])
        sha = self.upstream_at("2090-01-01T00:00:00Z", "Sources/a.txt", "1\n")
        self.ok(self.sync())
        self.upstream_at("2090-01-01T01:00:00Z", "VERSION", "0.61.0\n")
        self.ok(self.sync())
        self.assertEqual(self.canary_map(), self.expected_map([sha]))
        self.assertEqual(self.version("refs/heads/canary"), "0.61.0")

    def test_a_map_without_a_final_newline_is_appended_to_cleanly(self):
        self.s.on_origin("canary", MAP, f"0.60.0 {self.base}")
        sha = self.upstream_at("2090-01-01T00:00:00Z", "Sources/a.txt", "1\n")
        self.ok(self.sync())
        self.assertEqual(self.canary_map(), self.expected_map([sha]))

    def test_an_unreadable_site_leaves_the_map_and_merges(self):
        self.three_releases()
        done = self.s.sync("--changelog", str(self.s.root / "nowhere"), "--now", LATER)
        self.ok(done)
        self.assertIn("::notice::canary: upstream versions unchanged", done.stdout)
        self.assertEqual(self.canary_map(), self.expected_map([]))
        self.assertIn("canary: merged", done.stdout)

    def test_canary_up_to_date_gets_the_record_alone(self):
        self.upstream_at("2090-01-01T00:00:00Z", "Sources/a.txt", "1\n")
        self.ok(self.s.sync("--changelog", self.site, "--now", "2090-01-01T00:00:00Z"))
        self.assertEqual(self.canary_map(), self.expected_map([]))
        merged = self.s.ref("canary")
        done = self.sync()
        self.ok(done)
        self.assertIn("canary: up to date", done.stdout)
        self.assertEqual(self.parents("refs/heads/canary"), [merged])
        self.assertEqual(self.canary_map(), self.expected_map([self.s.upstream_tip()]))

    def test_the_record_lands_alone_when_the_routine_takes_the_merge(self):
        refused = {"prs": [], "refuse_merge": {"merge": "Repository rule violations found"}}
        for name, setup in (("workflow", lambda: self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")),
                            ("refused", lambda: self.s.set_state(refused))):
            with self.subTest(name):
                self.setUp()
                before = self.s.ref("canary")
                shas = self.three_releases()
                setup()
                self.ok(self.sync())
                self.assertEqual(self.parents("refs/heads/canary"), [before])
                self.assertEqual(self.canary_map(), self.expected_map(shas))
                self.assertIn("canary", [p["base"] for p in self.s.prs()])

    def test_the_record_lands_even_when_the_pull_request_fails(self):
        shas = self.three_releases()
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.s.set_state({"prs": [], "fail_posts": True})
        self.assertEqual(self.sync().returncode, 1)
        self.assertEqual(self.canary_map(), self.expected_map(shas))

    def test_a_damaged_map_is_an_error_and_canary_still_merges(self):
        self.s.on_origin("canary", MAP, "0.60.0 nonsense\n")
        tip = self.upstream_at("2090-01-01T00:00:00Z", "Sources/a.txt", "1\n")
        done = self.sync()
        self.assertEqual(done.returncode, 1)
        self.assertIn("is damaged", done.stdout)
        self.assertEqual(self.s.git("rev-parse", "refs/heads/canary^2", cwd=self.s.origin_git), tip)
        self.assertEqual(self.canary_map(), ["0.60.0 nonsense"])


class ParserTest(unittest.TestCase):
    PAGE = (FIXTURES / "0.60.html").read_text()
    ANCHOR = '<a href="/changelog/nightly/202612100317">0.60.0</a>'

    def test_the_feed_gives_the_mac_releases_only(self):
        feed = (FIXTURES / "feed.xml").read_text()
        self.assertIn("/changelog/iphone-", feed)
        self.assertEqual(module.feed_minors(feed), [(0, minor) for minor in range(55, 61)])

    def test_each_page_gives_its_build(self):
        # Stamps are Los Angeles time, eight hours behind UTC in December.
        self.assertEqual(fixture_builds(), {
            "0.56.1": utc(2026, 12, 2, 7, 43), "0.57.0": utc(2026, 12, 2, 21, 27),
            "0.58.0": utc(2026, 12, 4, 0, 28), "0.59.0": utc(2026, 12, 5, 8, 44),
            "0.60.0": utc(2026, 12, 10, 11, 17)})

    def test_an_ambiguous_fall_back_time_takes_the_first(self):
        self.assertEqual(module.stamp_time("202611010130"), utc(2026, 11, 1, 8, 30))

    def site(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        directory = Path(tmp.name)
        (directory / "feed.xml").write_text(feed_of("0.60"))
        (directory / "0.60.html").write_text(self.PAGE)
        return directory

    def refused(self, directory):
        with self.assertRaises(module.SiteError) as caught:
            module.site_builds(str(directory), "0.60.0")
        message = str(caught.exception)
        for text in ("::error::", "\n", "$("):
            self.assertNotIn(text, message)
        return message

    def test_refuses_pages_that_do_not_parse(self):
        self.assertIn(self.ANCHOR, self.PAGE)
        stamp, version = "202612100317", "0.60.0"
        anchors = [self.ANCHOR.replace(version, bad) for bad in
                   ("0.60", "0.60.0.1", "0.60.0-rc1", "0.61.0", "0.60.99999", "0.60.0 $(x)", "\n::error::x",
                    "0.\u0666\u0660.0")]
        anchors += [self.ANCHOR.replace(stamp, bad) for bad in
                    ("2026121003170", "20261210031", "202613100317", "202603080230", "999912312359",
                     "999912311400")]
        anchors += ["", self.ANCHOR + '<a href="https://evil.example/">0.60.1</a>']
        pages = [self.PAGE.replace(self.ANCHOR, anchor) for anchor in anchors]
        pages += [self.PAGE.replace(self.ANCHOR, "").replace("</body>", self.ANCHOR + "</body>"),
                  self.PAGE.replace('class="cl-meta"', 'class="other"')]
        directory = self.site()
        for number, page in enumerate(pages):
            with self.subTest(number):
                (directory / "0.60.html").write_text(page)
                self.refused(directory)

    def test_refuses_bad_bodies_and_feeds(self):
        directory = self.site()
        for name, body in (("0.60.html", b"\xff\xfe"), ("0.60.html", b" " * (module.MAX_BODY + 1)),
                           ("feed.xml", b"<rss></rss>"), ("feed.xml", feed_of("0.60").encode()[:-10]),
                           ("feed.xml", feed_of(*(f"0.{m}" for m in range(60, 67))).encode())):
            with self.subTest(name=name, size=len(body)):
                saved = (directory / name).read_bytes()
                (directory / name).write_bytes(body)
                self.refused(directory)
                (directory / name).write_bytes(saved)


class HistoryTest(unittest.TestCase):
    """The rules against upstream's real history up to 92d965a and the saved pages."""

    def setUp(self):
        lines = fixture_history()
        self.history = [(sha, at) for sha, at, _ in lines]
        self.order = [sha for sha, _, _ in lines]
        self.bumps = {version: sha for (sha, _, version), (_, _, before) in zip(lines, lines[1:])
                      if version != before}

    def is_ancestor(self, older, newer):
        return self.order.index(older) >= self.order.index(newer)

    def recorded(self, decisions):
        return {version: sha[:7] for kind, version, sha in decisions if kind == "record"}

    def test_records_each_release_and_refuses_the_one_without_code(self):
        decisions = module.decide([], fixture_builds(), self.bumps, self.history, utc(2026, 12, 14), self.is_ancestor)
        self.assertEqual(self.recorded(decisions), {
            "0.56.0": "2511147", "0.56.1": "a5317a5", "0.57.0": "1b610fb", "0.59.0": "4453fc9", "0.60.0": "92d965a"})
        self.assertEqual([version for kind, version, _ in decisions if kind == "refuse"], ["0.58.0"])

    def test_the_stamp_rule_alone_agrees_with_the_bumps(self):
        builds = fixture_builds()
        del builds["0.58.0"]
        decisions = module.decide([], builds, {}, self.history, utc(2026, 12, 14), self.is_ancestor)
        self.assertEqual(self.recorded(decisions),
                         {"0.56.1": "a5317a5", "0.57.0": "1b610fb", "0.59.0": "4453fc9", "0.60.0": "92d965a"})


class DecideTest(unittest.TestCase):
    # Commits c1 (oldest) to c5, one a day.
    HISTORY = [(f"c{day}", int(utc(2026, 1, day).timestamp())) for day in range(5, 0, -1)]

    def decide(self, builds, bumps=None, recorded=(("0.1.0", "c1"),), now=utc(2026, 2, 1), history=None):
        line = [sha for sha, _ in self.HISTORY]
        return module.decide(list(recorded), builds, bumps or {}, history or self.HISTORY, now,
                             lambda a, b: a in line and line.index(a) >= line.index(b))

    def test_a_bump_beats_the_stamp(self):
        self.assertEqual(self.decide({"0.2.0": utc(2026, 1, 4)}, {"0.2.0": "c2"}), [("record", "0.2.0", "c2")])

    def test_the_stamp_takes_the_tip_three_hours_later(self):
        self.assertEqual(self.decide({"0.2.0": utc(2026, 1, 2, 21)}), [("record", "0.2.0", "c3")])
        self.assertEqual(self.decide({"0.2.0": utc(2026, 1, 2, 20, 59)}), [("record", "0.2.0", "c2")])

    def test_nothing_is_recorded_from_a_waiting_version_up(self):
        builds = {"0.2.0": utc(2026, 1, 3), "0.3.0": utc(2026, 1, 4)}
        self.assertEqual(self.decide(builds, {"0.3.0": "c5"}, now=utc(2026, 1, 3, 2)),
                         [("wait", "0.2.0", utc(2026, 1, 3, 3))])
        self.assertEqual([d[:2] for d in self.decide(builds, {"0.3.0": "c5"}, now=utc(2026, 1, 3, 3))],
                         [("record", "0.2.0"), ("record", "0.3.0")])

    def test_refuses_what_it_cannot_place(self):
        for builds, recorded, why in (
                ({"0.2.0": utc(2025, 1, 1)}, (("0.1.0", "c1"),), "no commit"),
                ({"0.4.0": utc(2026, 1, 3)}, (("0.1.0", "c1"),), "too far"),
                ({"1.1.0": utc(2026, 1, 3)}, (("0.1.0", "c1"),), "too far"),
                ({"0.2.0": utc(2026, 1, 3)}, (("0.1.0", "c3"),), "nothing past"),
                ({"0.2.0": utc(2026, 1, 3)}, (("0.1.0", "gone"),), "nothing past")):
            with self.subTest(why=why, builds=builds):
                (kind, _, reason), = self.decide(builds, recorded=recorded)
                self.assertEqual(kind, "refuse")
                self.assertIn(why, reason)

    def test_a_bump_may_jump(self):
        self.assertEqual(self.decide({}, {"1.0.0": "c3"}), [("record", "1.0.0", "c3")])

    def test_a_refused_version_does_not_stop_the_next(self):
        decisions = self.decide({"0.2.0": utc(2026, 1, 1), "0.3.0": utc(2026, 1, 3)})
        self.assertEqual([d[:2] for d in decisions], [("refuse", "0.2.0"), ("record", "0.3.0")])

    def test_versions_at_or_below_the_map_are_ignored(self):
        recorded = (("0.1.0", "c1"), ("0.3.0", "c3"))
        self.assertEqual(self.decide({"0.2.0": utc(2026, 1, 4)}, {"0.3.0": "c5"}, recorded=recorded), [])


HEAD = "a" * 40


def at_head(**fields):
    return {"head": {"sha": HEAD}} | fields


class MergeTest(unittest.TestCase):
    """merge_pr against canned answers, on a clock that moves only when it sleeps."""

    def merge(self, answers, put=(0, '{"merged": true}', "")):
        now = [0.0]
        clock = mock.Mock(monotonic=lambda: now[0], sleep=lambda seconds: now.__setitem__(0, now[0] + seconds))
        done = subprocess.CompletedProcess([], *put)
        opts = argparse.Namespace(repo="Serubin/yab", branch="main", merge_into="canary", review_path=None,
                                  upstream_repo="yetanotherbrowser/yab", upstream_url="u", changelog="c", now=None)
        with mock.patch.object(module, "time", clock), \
                mock.patch.object(module, "gh", side_effect=answers) as gh, \
                mock.patch.object(module, "gh_run", return_value=done) as gh_run:
            why = module.Sync(opts).merge_pr(7, "merge", "title", "message", HEAD)
        return why, gh.call_count, gh_run.call_count, now[0]

    def test_waits_for_github_to_compute_mergeability(self):
        self.assertEqual(self.merge([at_head(mergeable=None), at_head(mergeable=None), at_head(mergeable=True)]),
                         (None, 3, 1, 2 * module.MERGEABLE_POLL))

    def test_tries_the_merge_when_mergeability_never_settles(self):
        why, gets, puts, waited = self.merge(lambda *_: at_head(mergeable=None))
        self.assertEqual((why, puts), (None, 1))
        self.assertGreaterEqual(waited, module.MERGEABLE_WAIT)
        self.assertLessEqual(gets, module.MERGEABLE_WAIT // module.MERGEABLE_POLL + 2)

    def test_an_unmergeable_pull_request_is_not_merged(self):
        self.assertEqual(self.merge([at_head(mergeable=False, mergeable_state="dirty")]),
                         ("GitHub can't merge it (dirty)", 1, 0, 0))

    def test_a_refusal_is_one_line(self):
        why, *_ = self.merge([at_head(mergeable=True)], put=(1, "", "gh: no\n::error::forged (HTTP 405)\n"))
        self.assertEqual(why, "gh: no ::error::forged (HTTP 405)")

    def test_an_unconfirmed_merge_is_a_refusal(self):
        for body in ('{"merged": false}', "", "[]"):
            with self.subTest(body=body):
                why, *_ = self.merge([at_head(mergeable=True)], put=(0, body, ""))
                self.assertEqual(why, "GitHub didn't confirm the merge")

    def test_a_moved_head_is_not_merged(self):
        self.assertEqual(self.merge([{"head": {"sha": "b" * 40}, "mergeable": True}]), (module.MOVED, 1, 0, 0))
        why, *_ = self.merge([at_head(mergeable=True)], put=(1, "", "gh: Head branch was modified (HTTP 409)"))
        self.assertIs(why, module.MOVED)

    def test_a_failed_lookup_is_a_refusal(self):
        why, _, puts, _ = self.merge(module.SyncError("gh api failed: boom"))
        self.assertEqual((why, puts), ("gh api failed: boom", 0))


class Server(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.endswith("/away"):
            self.send_response(302)
            self.send_header("Location", f"http://localhost:{self.server.server_port}/changelog/ok")
        elif self.path.endswith("/near"):
            self.send_response(302)
            self.send_header("Location", "/changelog/ok")
        elif self.path.endswith("/slow"):
            time.sleep(1)
            return
        elif self.path.endswith("/short"):
            self.send_response(200)
            self.send_header("Content-Length", "100")
        elif self.path.endswith("/ok"):
            self.send_response(200)
        else:
            self.send_response(500, "::error::reason")
        self.end_headers()
        if self.path.endswith(("/ok", "/short")):
            self.wfile.write(b"fine")

    def log_message(self, *args):
        pass


class FetchTest(unittest.TestCase):
    def setUp(self):
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{server.server_port}/changelog"
        patch = mock.patch.dict(os.environ, {"no_proxy": "*"})
        patch.start()
        self.addCleanup(patch.stop)

    def refused(self, name):
        with self.assertRaises(module.SiteError) as caught:
            module.fetch_text(self.base, name)
        return str(caught.exception)

    def test_reads_a_page_and_follows_a_redirect_on_site(self):
        self.assertEqual(module.fetch_text(self.base, "ok"), "fine")
        self.assertEqual(module.fetch_text(self.base, "near"), "fine")

    def test_refuses_a_redirect_off_site(self):
        self.assertEqual(self.refused("away"), f"{self.base}/away: HTTP 302")

    def test_an_error_status_carries_no_server_text(self):
        self.assertEqual(self.refused("boom"), f"{self.base}/boom: HTTP 500")

    def test_refuses_a_cut_off_body(self):
        self.assertIn(f"{self.base}/short: ", self.refused("short"))

    def test_a_slow_response_times_out(self):
        with mock.patch.object(module, "TIMEOUT", 0.2):
            self.assertIn("Timeout", self.refused("slow"))

    def test_the_whole_read_has_a_deadline(self):
        with mock.patch.object(module, "SITE_DEADLINE", 0.2), \
                mock.patch.object(module, "read_changelog", lambda *_: time.sleep(1)):
            with self.assertRaises(module.SiteError) as caught:
                module.site_builds(self.base, "0.60.0")
        self.assertIn("TimeoutError", str(caught.exception))


class DryRunTest(unittest.TestCase):
    """`versions` over the saved pages and a replay of upstream's history: the same times and VERSIONs."""

    def setUp(self):
        self.s = Scratch(self)
        repo = self.s.root / "replay"
        self.s.git("init", "-q", "-b", "upstream", str(repo))
        history = fixture_history()[::-1]
        stream = []
        for mark, (_, at, version) in enumerate(history, 1):
            text = f"{version}\n"
            stream += ["commit refs/heads/upstream", f"mark :{mark}", f"committer t <t@example.com> {at} +0000",
                       "data 1", "c", "M 644 inline VERSION", f"data {len(text)}", text]
        subprocess.run([REAL_GIT, "fast-import", "--quiet"], cwd=repo, env=self.s.env, check=True,
                       input="\n".join(stream), capture_output=True, text=True)
        shas = self.s.git("rev-list", "--reverse", "upstream", cwd=repo).split()
        self.replayed = {real[:7]: sha for (real, _, _), sha in zip(history, shas)}
        self.s.git("checkout", "-q", "-b", "canary", "upstream", cwd=repo)
        self.s.write(repo, MAP, f"0.56.0 {self.replayed['2511147']}\n")
        self.s.commit(repo, "map")
        self.repo = repo

    def versions(self, *extra):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "versions", "--upstream-ref", "upstream",
                               "--canary", "canary", *extra], cwd=self.repo, env=self.s.env,
                              capture_output=True, text=True)

    def state(self):
        return (self.s.git("for-each-ref", cwd=self.repo), self.s.git("status", "--porcelain", cwd=self.repo),
                (self.repo / MAP).read_text())

    def test_prints_the_decisions_and_changes_nothing(self):
        before = self.state()
        done = self.versions("--changelog", str(FIXTURES), "--now", "2026-12-14T00:00:00+00:00")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        sha = self.replayed
        self.assertEqual(done.stdout.splitlines(), [
            f"record 0.56.1 {sha['a5317a5']}", f"record 0.57.0 {sha['1b610fb']}",
            f"refuse 0.58.0: {sha['1b610fb'][:12]} has nothing past 0.57.0's commit",
            f"record 0.59.0 {sha['4453fc9']}", f"record 0.60.0 {sha['92d965a']}", "canary would adopt 0.60.0"])
        self.assertEqual(self.state(), before)

    def test_says_when_a_version_is_still_settling(self):
        done = self.versions("--changelog", str(FIXTURES), "--now", "2026-12-10T12:00:00+00:00")
        self.assertEqual(done.stdout.splitlines()[-2:],
                         ["wait 0.60.0 until 2026-12-10T14:17Z", "canary would adopt 0.59.0"], done.stderr)

    def test_an_unreadable_site_still_answers(self):
        done = self.versions("--changelog", str(self.s.root / "nowhere"))
        self.assertEqual(done.returncode, 0, done.stdout)
        # VERSION at the tip is the floor.
        self.assertEqual(done.stdout.splitlines()[-1], "canary would adopt 0.59.0")

    def test_now_needs_an_offset(self):
        done = self.versions("--now", "2090-01-01T00:00:00")
        self.assertEqual(done.returncode, 2)
        self.assertIn("offset", done.stderr)


class FireTest(unittest.TestCase):
    def setUp(self):
        self.s = Scratch(self)
        self.s.upstream(".github/workflows/ci.yml", "name: ci2\n")
        self.tip = self.s.upstream_tip()

    def ok(self, done):
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def marker(self, sha):
        return f"<!-- sync-routine-fired: {sha} -->"

    def open_prs(self, **main):
        """Both sync pull requests already open; canary's is marked as fired."""
        self.s.set_state({"prs": [self.s.pr("main", 7, **main),
                                  self.s.pr("canary", 8, body=self.marker(self.tip))]})

    def test_new_pull_request_is_fired(self):
        self.s.set_state({"prs": [self.s.pr("canary", 8, body=self.marker(self.tip))]})
        self.ok(self.s.sync())
        self.assertEqual(self.s.fired(), [{"number": 101, "base": "main", "head_sha": self.tip}])
        text = json.loads(self.s.outputs()["fire_body"])["text"]
        for fact in ("#101", "base main", self.tip, "reason: workflows"):
            self.assertIn(fact, text)
        self.assertNotIn("ci.yml", text)

    def test_both_pull_requests_fire_in_one_body(self):
        self.ok(self.s.sync())
        self.assertEqual([(p["number"], p["base"]) for p in self.s.fired()], [(100, "main"), (101, "canary")])
        text = json.loads(self.s.outputs()["fire_body"])["text"]
        self.assertIn("#100: base main", text)
        self.assertIn("#101: base canary", text)

    def test_nothing_to_sync_outputs_empty_fire(self):
        self.s = Scratch(self)
        self.ok(self.s.sync())
        self.assertEqual(self.s.fired(), [])

    def test_failed_fetch_still_outputs_empty_fire(self):
        shutil.rmtree(self.s.upstream_git)
        done = self.s.sync()
        self.assertEqual(done.returncode, 1)
        self.assertEqual(self.s.fired(), [])
        self.assertIn("git -c", self.s.summary.read_text())

    def test_open_pull_request_without_marker_is_fired(self):
        self.open_prs()
        self.ok(self.s.sync())
        self.assertEqual([p["number"] for p in self.s.fired()], [7])

    def test_marker_for_current_head_is_not_fired_again(self):
        self.open_prs(body=f"text\r\n\r\n{self.marker(self.tip)}\r\n")
        self.ok(self.s.sync())
        self.assertEqual(self.s.fired(), [])

    def test_marker_for_old_head_is_fired(self):
        self.open_prs(body=self.marker("0" * 40))
        self.ok(self.s.sync())
        self.assertEqual([p["number"] for p in self.s.fired()], [7])

    def test_a_reused_pull_request_is_rewritten_for_a_new_reason(self):
        body = f"Merging upstream conflicts in:\n\n<!-- sync-reason: conflicts -->\n\n{self.marker(self.tip)}"
        self.s.set_state({"prs": [self.s.pr("main", 7, body=body)]})
        self.ok(self.s.sync())
        pr = self.s.prs()[0]
        self.assertIn("changes CI configuration", pr["body"])
        self.assertIn("`.github/workflows/ci.yml`", pr["body"])
        self.assertIn("<!-- sync-reason: workflows -->", pr["body"])
        self.assertNotIn("conflicts", pr["body"])
        self.assertTrue(pr["body"].endswith(self.marker(self.tip)))
        self.assertNotIn(7, [p["number"] for p in self.s.fired()])
        patched = len(self.s.patches())
        self.ok(self.s.sync())
        self.assertEqual(len(self.s.patches()), patched)

    def test_held_pull_request_is_not_fired(self):
        self.open_prs(labels=("upstream-sync", "sync-hold"))
        self.ok(self.s.sync())
        self.assertEqual(self.s.fired(), [])

    def test_strangers_pull_request_is_not_fired(self):
        self.s.set_state({"prs": [self.s.pr("main", 7, author="stranger"),
                                  self.s.pr("canary", 8, author="stranger")]})
        self.assertEqual(self.s.sync().returncode, 1)
        self.assertEqual(self.s.fired(), [])

    def test_file_name_cannot_forge_a_marker_line(self):
        self.s.upstream(f".github/workflows/x\n{self.marker('1' * 40)}\ny.yml", "name: x\n")
        self.ok(self.s.sync())
        for pr in self.s.prs():
            self.assertEqual(module.MARKER.findall(pr["body"]), [])
            self.assertEqual(module.REASON.findall(pr["body"]), ["workflows"])

    def fired_json(self, number, sha=None):
        return json.dumps([{"number": number, "base": "main", "head_sha": sha or self.tip}])

    def test_mark_fired_appends_marker_and_keeps_body(self):
        self.s.set_state({"prs": [self.s.pr("main", 7, body="Upstream changes.\n\n- `a`")]})
        self.ok(self.s.mark(self.fired_json(7)))
        self.assertEqual(self.s.prs()[0]["body"], f"Upstream changes.\n\n- `a`\n\n{self.marker(self.tip)}")

    def test_mark_fired_replaces_old_marker(self):
        self.s.set_state({"prs": [self.s.pr("main", 7, body=f"text\n\n{self.marker('0' * 40)}")]})
        self.ok(self.s.mark(self.fired_json(7)))
        self.assertEqual(self.s.prs()[0]["body"], f"text\n\n{self.marker(self.tip)}")

    def test_mark_fired_skips_closed_and_foreign_pull_requests(self):
        self.s.set_state({"prs": [self.s.pr("main", 7, state="closed"), self.s.pr("canary", 8, author="stranger")]})
        for number in (7, 8):
            self.ok(self.s.mark(self.fired_json(number)))
        self.assertEqual(self.s.patches(), [])

    def test_mark_fired_rejects_bad_input(self):
        self.s.set_state({"prs": [self.s.pr("main", 7)]})
        good = {"number": 7, "head_sha": self.tip}
        bad = [{"number": 7, "head_sha": "zz"}, {"number": "7", "head_sha": self.tip},
               {"number": True, "head_sha": self.tip}, {"number": 0, "head_sha": self.tip}]
        for fired in [json.dumps([good, entry]) for entry in bad] + ["not json", "{}"]:
            self.assertEqual(self.s.mark(fired).returncode, 1, fired)
        self.assertEqual(self.s.calls(), [])
        self.assertIn("--fired must be", self.s.summary.read_text())

    def test_mark_fired_marks_the_rest_after_a_failure(self):
        self.s.set_state({"prs": [self.s.pr("main", 7)]})
        done = self.s.mark(json.dumps([{"number": 99, "head_sha": self.tip}, {"number": 7, "head_sha": self.tip}]))
        self.assertEqual(done.returncode, 1)
        self.assertIn("#99", self.s.summary.read_text())
        self.assertIn(self.marker(self.tip), self.s.prs()[0]["body"])

    def test_fire_then_mark_then_rerun_fires_nothing(self):
        self.ok(self.s.sync())
        self.assertEqual(len(self.s.fired()), 2)
        self.ok(self.s.mark(self.s.outputs()["fire"]))
        self.ok(self.s.sync())
        self.assertEqual(self.s.fired(), [])

    def test_new_head_after_mark_fires_again(self):
        self.ok(self.s.sync())
        self.ok(self.s.mark(self.s.outputs()["fire"]))
        tip = self.s.upstream("Sources/a.txt", "two\n")
        self.ok(self.s.sync())
        self.assertEqual([p["head_sha"] for p in self.s.fired()], [tip, tip])


if __name__ == "__main__":
    unittest.main()
