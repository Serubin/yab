#!/usr/bin/env python3
"""sync-upstream.py against scratch bare repos, a pre-receive hook that refuses workflow pushes, and a stub gh.

usage: python3 -I scripts/fork/test_sync_upstream.py
"""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("sync-upstream.py")
REAL_GIT = shutil.which("git")

# GitHub's refusal, as a hook: a new commit that differs from its first parent under .github/workflows/ (or refuse-path).
HOOK = r"""#!/bin/sh
if [ -e "$GIT_DIR/reject-other" ]; then echo 'remote: error: pretend failure' >&2; exit 1; fi
[ -e "$GIT_DIR/allow-workflows" ] && exit 0
zero=0000000000000000000000000000000000000000
refused="$(cat "$GIT_DIR/refuse-path" 2>/dev/null || echo .github/workflows/)"
while read old new ref; do
  [ "$new" = "$zero" ] && continue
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
import json, re, subprocess, sys
log, state_path = "LOG", "STATE"
git, upstream = "@GIT@", "@UPSTREAM@"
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
def tip():
    return subprocess.run([git, "--git-dir", upstream, "rev-parse", "refs/heads/main"],
                          check=True, capture_output=True, text=True).stdout.strip()
# An open pull request's head follows its branch.
for pr in state["prs"]:
    if pr["state"] == "open":
        pr["head"]["sha"] = tip()
one = re.fullmatch(r".*/pulls/(\d+)", endpoint)
def find(number):
    return next(p for p in state["prs"] if p["number"] == int(number))
def save():
    json.dump(state, open(state_path, "w"))
if state.get("fail_posts") and method == "POST" and endpoint.endswith("/pulls"):
    sys.stderr.write("gh: Resource not accessible by integration (HTTP 403)\n")
    sys.exit(1)
if method == "GET" and "/pulls?" in endpoint:
    query = dict(p.split("=", 1) for p in endpoint.split("?", 1)[1].split("&"))
    print(json.dumps([p for p in state["prs"] if p["base"] == query["base"] and p["state"] == "open"]))
elif method == "GET" and one:
    print(json.dumps(find(one[1])))
elif method == "PATCH" and one:
    find(one[1])["body"] = fields["body"]
    save()
    print(json.dumps(find(one[1])))
elif method == "POST" and endpoint.endswith("/pulls"):
    if fields.get("maintainer_can_modify") is not False:
        sys.stderr.write("gh: Fork collab can't be granted by someone without permission (HTTP 422)\n")
        sys.exit(1)
    pr = {"number": 100 + len(state["prs"]), "base": fields["base"], "state": "open",
          "head": {"label": fields["head"], "sha": tip()},
          "title": fields["title"], "body": fields["body"], "labels": [],
          "user": {"login": "github-actions[bot]"}}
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
                      .replace("@UPSTREAM@", str(self.upstream_git)))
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
        self.assertEqual(self.s.calls(), [])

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
        self.assertEqual(self.s.calls(), [])
        parents = self.s.git("rev-list", "--parents", "-n1", "refs/heads/canary", cwd=self.s.origin_git).split()
        self.assertEqual(len(parents), 3)

    def test_canary_clean_merge_pushes_with_upstream_as_second_parent(self):
        self.s.upstream("VERSION", "0.2.0\n")
        tip = self.s.upstream_tip()
        before = self.s.ref("canary")
        done = self.s.sync()
        self.ok(done)
        parents = self.s.git("rev-list", "--parents", "-n1", "refs/heads/canary", cwd=self.s.origin_git).split()
        self.assertEqual(parents[1:], [before, tip])
        subject = self.s.git("log", "-1", "--format=%s", "refs/heads/canary", cwd=self.s.origin_git)
        self.assertEqual(subject, "chore(upstream): Merge upstream 0.2.0 into canary")
        self.assertEqual(self.s.calls(), [])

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
        self.assertEqual([p for p in self.s.prs() if p["base"] == "canary"], [])

    def test_push_refused_for_workflows_falls_back_to_pr(self):
        before = (self.s.ref("main"), self.s.ref("canary"))
        (self.s.origin_git / "refuse-path").write_text("Sources/\n")
        self.s.upstream("Sources/a.txt", "two\n")
        self.ok(self.s.sync())
        self.assertEqual((self.s.ref("main"), self.s.ref("canary")), before)
        self.assertEqual(sorted(p["base"] for p in self.s.prs()), ["canary", "main"])
        self.assertIn("GitHub refused", self.s.prs()[0]["body"])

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
        self.assertEqual(self.s.calls(), [])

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
            self.assertNotIn("\n<!--", pr["body"])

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
