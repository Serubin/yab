#!/usr/bin/env python3
"""release-plan.py against a scratch git repo and fixture release and run JSON.

usage: python3 -I scripts/fork/test_release_plan.py
"""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("release-plan.py")
spec = importlib.util.spec_from_file_location("release_plan", SCRIPT)
plan = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plan)


def release(tag, at):
    return {"tagName": tag, "publishedAt": at, "isDraft": False, "isPrerelease": False}


def run(run_id, sha, at, **jobs):
    names = {"meta": "Version and flavors", "chromium": "Build chromium", "webkit": "Build webkit"}
    return {"databaseId": run_id, "headSha": sha, "createdAt": at,
            "jobs": [{"name": names[k], "conclusion": v} for k, v in jobs.items()]}


class Scratch:
    """A canary checkout with an upstream branch merged in, in a temp dir."""

    def __init__(self, test):
        tmp = tempfile.TemporaryDirectory()
        test.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env = env | {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                          "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                          "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
        self.git("init", "-q", "-b", "canary")
        self.commit("Sources/App.swift", "app")
        self.git("branch", "upstream")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.dir, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, path, text, branch="canary"):
        if branch != "canary":
            self.git("checkout", "-q", branch)
        file = Path(self.dir, path)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        self.git("add", path)
        self.git("commit", "-q", "-m", path)
        if branch != "canary":
            self.git("checkout", "-q", "canary")
        return self.git("rev-parse", branch)

    def set_version(self, version):
        """VERSION changes the way it does for real: upstream commits it and canary merges it."""
        self.commit("VERSION", f"{version}\n", branch="upstream")
        return self.merge_upstream()

    def merge_upstream(self):
        self.git("merge", "-q", "--no-edit", "upstream")
        return self.head()

    def tag(self, name, sha=None):
        self.git("tag", name, sha or self.head())

    def head(self):
        return self.git("rev-parse", "HEAD")

    def sync(self, releases, runs=(), upstream="0.51.0"):
        """The sync decision as the workflow runs it: through the CLI."""
        files = {}
        for name, data in (("releases", releases), ("runs", list(runs))):
            files[name] = Path(self.dir, f".{name}.json")
            files[name].write_text(json.dumps(data))
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "sync", "--releases", str(files["releases"]),
                              "--runs", str(files["runs"]), "--head", self.head(), "--upstream", upstream,
                              "--upstream-ref", "upstream"],
                             cwd=self.dir, env=self.env, check=True, capture_output=True, text=True).stdout
        return json.loads(out)


class released:
    """Context manager: pretend RELEASED is `flavors`."""

    def __init__(self, *flavors):
        self.flavors = flavors

    def __enter__(self):
        self.saved = plan.RELEASED
        plan.RELEASED = self.flavors

    def __exit__(self, *exc):
        plan.RELEASED = self.saved


def reasons(result):
    return {f["flavor"]: (f["release"], f["reason"]) for f in result["flavors"]}


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.repo = Scratch(self)

    def test_fresh_repo_releases_webkit(self):
        result = self.repo.sync([])
        self.assertEqual(result["engines"], "webkit")
        self.assertEqual(reasons(result), {"webkit": (True, "no release yet")})

    def test_both_current_releases_nothing(self):
        self.repo.tag("v0.51.0-r1")
        self.repo.tag("v0.51.0-r1-webkit")
        result = self.repo.sync([release("v0.51.0-r1", "2026-11-20T01"), release("v0.51.0-r1-webkit", "2026-11-20T02")])
        self.assertEqual(result["engines"], "none")
        self.assertIn("canary's head", reasons(result)["webkit"][1])

    def test_upstream_bump_releases_webkit(self):
        self.repo.set_version("0.51.0")
        self.repo.tag("v0.51.0-r1")
        self.repo.tag("v0.51.0-r1-webkit")
        self.repo.commit("Sources/Up.swift", "0.51.1", branch="upstream")
        self.repo.set_version("0.51.1")
        result = self.repo.sync([release("v0.51.0-r1", "2026-11-20T01"), release("v0.51.0-r1-webkit", "2026-11-20T02")],
                                upstream="0.51.1")
        self.assertEqual(result["engines"], "webkit")
        self.assertEqual(reasons(result)["webkit"], (True, "upstream 0.51.0 -> 0.51.1 since v0.51.0-r1-webkit"))

    def test_fork_change_releases_webkit(self):
        self.repo.tag("v0.51.0-r1")
        self.repo.tag("v0.51.0-r1-webkit")
        self.repo.commit("Sources/Other.swift", "fork")
        result = self.repo.sync([release("v0.51.0-r1", "2026-11-20T01"), release("v0.51.0-r1-webkit", "2026-11-20T02")])
        self.assertEqual(result["engines"], "webkit")
        self.assertEqual(reasons(result)["webkit"], (True, "fork changes since v0.51.0-r1-webkit: 1"))

    def test_docs_ci_and_upstream_commits_release_nothing(self):
        self.repo.tag("v0.51.0-r1")
        self.repo.tag("v0.51.0-r1-webkit")
        self.repo.commit("docs/x.md", "doc")
        self.repo.commit(".github/workflows/x.yml", "ci")
        self.repo.commit("Sources/Up.swift", "upstream", branch="upstream")
        self.repo.merge_upstream()
        result = self.repo.sync([release("v0.51.0-r1", "2026-11-20T01"), release("v0.51.0-r1-webkit", "2026-11-20T02")])
        self.assertEqual(result["engines"], "none")

    def test_chromium_missing_at_head_is_never_asked_for(self):
        # The 0.51.0 case: the Chromium build is missing at head. Chromium isn't released, so sync ignores it.
        self.repo.tag("v0.50.2-r1")
        self.repo.tag("v0.50.2-r1-webkit")
        older = self.repo.commit("Sources/Pane.swift", "rename")
        self.repo.commit("Sources/Up.swift", "0.51", branch="upstream")
        head = self.repo.merge_upstream()
        self.repo.tag("v0.51.0-r1-webkit")
        releases = [release("v0.50.2-r1", "2026-11-20T06:12"), release("v0.50.2-r1-webkit", "2026-11-20T06:59"),
                    release("v0.51.0-r1-webkit", "2026-11-21T01:57"),
                    release("v0.47.19-202611191115", "2026-11-19T15:57"), release("cef-patched-1", "2026-11-22")]
        runs = [run(2, head, "2026-11-20T22", meta="success", webkit="success"),
                run(1, older, "2026-11-20T18", meta="success", chromium="cancelled", webkit="cancelled")]
        result = self.repo.sync(releases, runs)
        self.assertEqual(result["engines"], "none")
        self.assertEqual([f["flavor"] for f in result["flavors"]], ["webkit"])

    def test_chromium_tags_never_change_the_ask(self):
        # Chromium's newest tag is older than WebKit's, or missing: WebKit alone decides.
        self.repo.tag("v0.51.0-r1")
        self.repo.tag("v0.51.0-r1-webkit")
        head = self.repo.commit("Sources/Other.swift", "fork")
        self.repo.tag("v0.51.0-r2-webkit")
        older_chromium = [release("v0.51.0-r1", "2026-11-20T01"), release("v0.51.0-r1-webkit", "2026-11-20T02"),
                          release("v0.51.0-r2-webkit", "2026-11-20T03")]
        no_chromium = older_chromium[1:]
        for releases in (older_chromium, no_chromium):
            result = self.repo.sync(releases, [run(1, head, "2026-11-20T03", meta="success", webkit="success")])
            self.assertEqual(result["engines"], "none")
            self.assertEqual([f["flavor"] for f in result["flavors"]], ["webkit"])
        self.repo.commit("Sources/More.swift", "fork")
        for releases in (older_chromium, no_chromium):
            self.assertEqual(self.repo.sync(releases)["engines"], "webkit")

    def test_webkit_missing_at_head(self):
        self.repo.tag("v0.51.0-r1")
        result = self.repo.sync([release("v0.51.0-r1", "2026-11-20T01")])
        self.assertEqual(result["engines"], "webkit")
        self.assertEqual(reasons(result)["webkit"], (True, "no release yet"))

    def test_failed_flavor_at_head_is_not_retried(self):
        self.repo.tag("v0.50.2-r1")
        self.repo.tag("v0.50.2-r1-webkit")
        head = self.repo.commit("Sources/Other.swift", "fork")
        releases = [release("v0.50.2-r1", "2026-11-20T01"), release("v0.50.2-r1-webkit", "2026-11-20T02")]
        for conclusion in ("failure", "cancelled", "timed_out"):
            with self.subTest(conclusion=conclusion):
                runs = [run(3, head, "2026-11-20T03", meta="success", webkit=conclusion)]
                result = self.repo.sync(releases, runs, upstream="0.50.2")
                self.assertEqual(result["engines"], "none")
                self.assertIn(f"build webkit ended {conclusion}", reasons(result)["webkit"][1])

    def test_later_run_without_the_flavor_keeps_it_blocked(self):
        self.repo.tag("v0.50.2-r1")
        self.repo.tag("v0.50.2-r1-webkit")
        head = self.repo.commit("Sources/Other.swift", "fork")
        runs = [run(4, head, "2026-11-20T04", meta="success", chromium="success"),
                run(3, head, "2026-11-20T03", meta="success", chromium="failure", webkit="failure")]
        result = self.repo.sync([release("v0.50.2-r1", "2026-11-20T01"), release("v0.50.2-r1-webkit", "2026-11-20T02")],
                                runs, upstream="0.50.2")
        self.assertEqual(result["engines"], "none")

    def test_failed_version_step_blocks_the_release(self):
        runs = [run(5, self.repo.head(), "2026-11-20T05", meta="failure")]
        self.assertEqual(self.repo.sync([], runs)["engines"], "none")

    def test_failure_at_an_older_commit_does_not_block(self):
        older = self.repo.head()
        self.repo.commit("Sources/Other.swift", "fork")
        runs = [run(6, older, "2026-11-20T06", meta="success", chromium="failure", webkit="failure")]
        self.assertEqual(self.repo.sync([], runs)["engines"], "webkit")


RELEASES = [release("v0.58.0-r1-webkit", "2026-11-28T01"), release("v0.58.0-r2-webkit", "2026-11-29T01"),
            release("v0.59.0-r1-webkit", "2026-11-30T01")]


class VersionTests(unittest.TestCase):
    """Versions come from VERSION at the commits, not from the tags' labels."""

    def setUp(self):
        self.repo = Scratch(self)

    def mislabelled(self, label="0.59.0", code="0.57.0"):
        """A release tagged `label` whose code has VERSION `code`; returns its commit."""
        sha = self.repo.set_version(code)
        self.repo.tag(f"v{label}-r1-webkit")
        return sha

    def released(self, label="0.59.0"):
        return [release(f"v{label}-r1-webkit", "2026-11-30T01")]

    def test_a_version_bump_since_the_tag_releases_with_the_versions(self):
        self.repo.set_version("0.51.0")
        self.repo.tag("v0.51.0-r1-webkit")
        self.repo.set_version("0.51.1")
        result = self.repo.sync(self.released("0.51.0"), upstream="0.51.1")
        self.assertEqual(reasons(result)["webkit"], (True, "upstream 0.51.0 -> 0.51.1 since v0.51.0-r1-webkit"))

    def test_a_tag_labelled_ahead_of_its_code_does_not_rerelease_that_code(self):
        self.mislabelled()
        result = self.repo.sync(self.released(), upstream="0.57.0")
        self.assertEqual(result["engines"], "none")
        self.assertIn("canary's head", reasons(result)["webkit"][1])

    def test_syncing_upstream_past_the_mislabelled_label_releases(self):
        self.mislabelled()
        self.repo.commit("Sources/Up.swift", "0.59", branch="upstream")
        self.repo.set_version("0.59.0")
        result = self.repo.sync(self.released(), upstream="0.59.0")
        self.assertEqual(reasons(result)["webkit"], (True, "upstream 0.57.0 -> 0.59.0 since v0.59.0-r1-webkit"))

    def test_a_version_below_the_label_with_a_fork_change_releases_for_the_change(self):
        self.mislabelled()
        self.repo.commit("Sources/Other.swift", "fork")
        result = self.repo.sync(self.released(), upstream="0.57.0")
        self.assertEqual(reasons(result)["webkit"], (True, "fork changes since v0.59.0-r1-webkit: 1"))

    def test_a_version_below_the_label_with_only_upstream_and_doc_commits_releases_nothing(self):
        self.mislabelled()
        self.repo.commit("docs/x.md", "doc")
        self.repo.commit("Sources/Up.swift", "upstream", branch="upstream")
        self.repo.merge_upstream()
        result = self.repo.sync(self.released(), upstream="0.57.0")
        self.assertEqual(result["engines"], "none")
        self.assertIn("beyond upstream commits", reasons(result)["webkit"][1])

    def test_an_older_version_is_not_upstream_shipping(self):
        self.repo.set_version("0.58.0")
        self.repo.tag("v0.58.0-r2-webkit")
        result = self.repo.sync([release("v0.58.0-r2-webkit", "2026-11-29T01")], upstream="0.57.0")
        self.assertEqual(result["engines"], "none")

    def test_a_tag_commit_without_a_version_file_falls_back_to_the_label(self):
        self.repo.tag("v0.51.0-r1-webkit")
        releases = [release("v0.51.0-r1-webkit", "2026-11-20T01")]
        self.assertEqual(self.repo.sync(releases, upstream="0.51.0")["engines"], "none")
        self.assertEqual(reasons(self.repo.sync(releases, upstream="0.51.1"))["webkit"],
                         (True, "upstream 0.51.0 -> 0.51.1 since v0.51.0-r1-webkit"))

    def test_a_malformed_version_file_at_the_tag_falls_back_to_the_label(self):
        self.repo.commit("VERSION", "garbage\n")
        self.repo.tag("v0.51.0-r1-webkit")
        releases = [release("v0.51.0-r1-webkit", "2026-11-20T01")]
        self.assertEqual(self.repo.sync(releases, upstream="0.51.0")["engines"], "none")
        self.assertEqual(self.repo.sync(releases, upstream="0.51.1")["engines"], "webkit")

    def test_the_newest_tag_is_the_one_published_last_even_when_its_version_is_lower(self):
        self.repo.set_version("0.58.0")
        self.repo.tag("v0.58.0-r2-webkit")
        self.repo.set_version("0.57.0")
        self.repo.tag("v0.57.0-r1-webkit")
        releases = [release("v0.58.0-r2-webkit", "2026-11-29T01"), release("v0.57.0-r1-webkit", "2026-11-30T01")]
        result = self.repo.sync(releases, upstream="0.57.0")
        self.assertEqual(result["engines"], "none")
        self.assertIn("v0.57.0-r1-webkit is canary's head", reasons(result)["webkit"][1])

    def mapped(self, version, sha):
        """Canary records `sha` as upstream's `version`, as the sync does."""
        return self.repo.commit(plan.upstream_version.MAP_PATH, f"{version} {sha}\n")

    def test_a_label_behind_its_code_releases_the_codes_version(self):
        upstream = self.repo.commit("Sources/Up.swift", "0.60", branch="upstream")
        self.repo.set_version("0.59.0")
        self.repo.tag("v0.59.0-r3-webkit")
        self.mapped("0.60.0", upstream)
        releases = [release("v0.59.0-r3-webkit", "2026-12-10T01")]
        result = self.repo.sync(releases, upstream="0.60.0")
        self.assertEqual(reasons(result)["webkit"], (True, "upstream 0.59.0 -> 0.60.0 since v0.59.0-r3-webkit"))
        refs = {f"v0.59.0-r{r}-webkit": str(r) for r in (1, 2, 3)}
        self.assertEqual(plan.plan_revision(refs, "0.60.0", "webkit", self.repo.head()), "0.60.0-r1")

    def test_a_release_of_the_mapped_version_is_not_repeated(self):
        upstream = self.repo.commit("Sources/Up.swift", "0.60", branch="upstream")
        self.repo.set_version("0.59.0")
        self.mapped("0.60.0", upstream)
        self.repo.tag("v0.60.0-r1-webkit")
        releases = [release("v0.60.0-r1-webkit", "2026-12-10T01")]
        self.assertEqual(self.repo.sync(releases, upstream="0.60.0")["engines"], "none")

    def test_a_version_below_the_baseline_is_not_released(self):
        self.repo.set_version("0.60.0")
        self.repo.tag("v0.60.0-r1-webkit")
        self.repo.commit("Sources/Other.swift", "fork")
        result = self.repo.sync(self.released("0.60.0"), upstream="0.59.0")
        self.assertEqual(reasons(result)["webkit"],
                         (False, "upstream 0.59.0 is below v0.60.0-r1-webkit's 0.60.0; not releasing"))

    def test_a_map_only_commit_is_not_a_fork_change(self):
        self.repo.set_version("0.59.0")
        self.repo.tag("v0.59.0-r1-webkit")
        self.mapped("0.60.0", "f" * 40)
        result = self.repo.sync(self.released(), upstream="0.59.0")
        self.assertEqual(result["engines"], "none")
        self.assertIn("beyond upstream commits", reasons(result)["webkit"][1])

    def test_revisions_across_the_transition(self):
        refs = {"v0.58.0-r1-webkit": "a", "v0.58.0-r2-webkit": "b", "v0.59.0-r1-webkit": "b"}
        self.assertEqual(plan.plan_revision(refs, "0.57.0", "webkit", "c"), "0.57.0-r1")
        self.assertEqual(plan.plan_revision(refs, "0.59.0", "webkit", "c"), "0.59.0-r2")
        self.assertEqual(plan.plan_revision(refs, "0.58.0", "webkit", "c"), "0.58.0-r3")


class NoRepo:
    def commit(self, tag):
        raise AssertionError("no tags to resolve")

    def version_at(self, tag):
        return None


class TurnedBackOnTests(unittest.TestCase):
    def test_sync_can_ask_for_both(self):
        with released("chromium", "webkit"):
            result = plan.plan_sync([], [], "head", "0.51.0", NoRepo())
        self.assertEqual(result["engines"], "all")
        self.assertEqual([f["flavor"] for f in result["flavors"]], ["chromium", "webkit"])

    def test_sync_asks_for_the_one_that_needs_it(self):
        releases = [release("v0.51.0-r1-webkit", "2026-11-20T02")]

        class Repo(NoRepo):
            def commit(self, tag):
                return "head"

        with released("chromium", "webkit"):
            result = plan.plan_sync(releases, [], "head", "0.51.0", Repo())
        self.assertEqual(result["engines"], "chromium")

    def test_matrix_builds_both_and_chromium_serves_pane(self):
        with released("chromium", "webkit"):
            both = plan.plan_matrix("all", "webkit")
            only = plan.plan_matrix("chromium", "webkit")
            webkit = plan.plan_matrix("webkit", "webkit")
        self.assertEqual([e["flavor"] for e in both["matrix"]["include"]], ["chromium", "webkit"])
        self.assertEqual(both["matrix"]["include"][0], {"flavor": "chromium", "feed_dir": "pane", "suffix": ""})
        self.assertEqual(both["feeds"], "chromium:pane webkit:pane/webkit")
        self.assertEqual([e["flavor"] for e in only["matrix"]["include"]], ["chromium"])
        self.assertEqual(only["feeds"], "chromium:pane webkit:pane/webkit")
        self.assertEqual(webkit["feeds"], "chromium:pane webkit:pane/webkit")

    def test_revision_builds_both(self):
        with released("chromium", "webkit"):
            self.assertEqual(plan.plan_revision({"v0.51.0-r1-webkit": "e823"}, "0.51.0", "chromium", "e823"), "0.51.0-r1")
            self.assertEqual(plan.plan_revision({"v0.51.0-r1-webkit": "e823"}, "0.51.0", "all", "e823"), "0.51.0-r2")


class MatrixTests(unittest.TestCase):
    WEBKIT = [{"flavor": "webkit", "feed_dir": "pane/webkit", "suffix": "-webkit"}]

    def test_all_and_webkit_build_webkit_only(self):
        for engines in ("all", "webkit"):
            with self.subTest(engines=engines):
                self.assertEqual(plan.plan_matrix(engines, "webkit")["matrix"], {"include": self.WEBKIT})

    def test_pane_feed_is_served_by_webkit(self):
        self.assertEqual(plan.plan_matrix("all", "webkit")["feeds"], "webkit:pane webkit:pane/webkit")

    def test_chromium_and_unknown_engines_fail(self):
        for engines in ("chromium", "bogus", ""):
            with self.subTest(engines=engines), self.assertRaises(plan.PlanError):
                plan.plan_matrix(engines, "webkit")

    def test_latest_must_be_released(self):
        for latest in ("chromium", "bogus"):
            with self.subTest(latest=latest), self.assertRaises(plan.PlanError):
                plan.plan_matrix("all", latest)

    def test_cli_prints_the_matrix_and_feeds(self):
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "matrix", "--engines", "all", "--latest", "webkit"],
                             check=True, capture_output=True, text=True)
        self.assertEqual(json.loads(out.stdout), {"matrix": {"include": self.WEBKIT},
                                                  "feeds": "webkit:pane webkit:pane/webkit"})

    def test_cli_refuses_chromium_on_stderr(self):
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "matrix", "--engines", "chromium", "--latest", "webkit"],
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 1)
        self.assertEqual(out.stdout, "")
        self.assertIn("chromium isn't released", out.stderr)


class RevisionTests(unittest.TestCase):
    def test_first_release_of_a_version(self):
        self.assertEqual(plan.plan_revision({"v0.50.2-r1": "a"}, "0.51.0", "all", "b"), "0.51.0-r1")

    def test_new_run_takes_the_next_r_of_either_flavor(self):
        refs = {"v0.51.0-r1": "a", "v0.51.0-r1-webkit": "a", "v0.51.0-r2-webkit": "b"}
        self.assertEqual(plan.plan_revision(refs, "0.51.0", "all", "c"), "0.51.0-r3")
        self.assertEqual(plan.plan_revision(refs, "0.51.0", "webkit", "c"), "0.51.0-r3")

    def test_all_and_webkit_give_the_same_version(self):
        for refs in ({}, {"v0.51.0-r1": "a"}, {"v0.51.0-r1-webkit": "a"}, {"v0.51.0-r1": "a", "v0.51.0-r1-webkit": "a"}):
            with self.subTest(refs=refs):
                self.assertEqual(plan.plan_revision(refs, "0.51.0", "all", "a"),
                                 plan.plan_revision(refs, "0.51.0", "webkit", "a"))

    def test_chromium_is_refused(self):
        with self.assertRaises(plan.PlanError):
            plan.plan_revision({}, "0.51.0", "chromium", "a")

    def test_webkit_fills_an_r_that_only_has_chromium_at_the_same_commit(self):
        self.assertEqual(plan.plan_revision({"v0.51.0-r1": "a"}, "0.51.0", "all", "a"), "0.51.0-r1")
        self.assertEqual(plan.plan_revision({"v0.51.0-r1": "a"}, "0.51.0", "webkit", "a"), "0.51.0-r1")

    def test_other_commit_or_unknown_commit_takes_the_next_r(self):
        self.assertEqual(plan.plan_revision({"v0.51.0-r1": "e823"}, "0.51.0", "webkit", "7964"), "0.51.0-r2")
        self.assertEqual(plan.plan_revision({"v0.51.0-r1": None}, "0.51.0", "webkit", "e823"), "0.51.0-r2")

    def test_a_webkit_tag_at_the_same_commit_takes_the_next_r(self):
        self.assertEqual(plan.plan_revision({"v0.51.0-r1-webkit": "e823"}, "0.51.0", "webkit", "e823"), "0.51.0-r2")
        self.assertEqual(plan.plan_revision({"v0.51.0-r1-webkit": "e823"}, "0.51.0", "all", "e823"), "0.51.0-r2")

    def test_only_the_newest_r_is_filled(self):
        refs = {"v0.51.0-r1": "e823", "v0.51.0-r2": "f00", "v0.51.0-r2-webkit": "f00"}
        self.assertEqual(plan.plan_revision(refs, "0.51.0", "webkit", "e823"), "0.51.0-r3")

    def test_other_versions_and_odd_tags_are_ignored(self):
        refs = {"v0.51.0-r9x": "a", "v0.51.01-r4": "a", "v0.5-r7": "a", "v0.51.0-r1": "a"}
        self.assertEqual(plan.plan_revision(refs, "0.51.0", "all", "b"), "0.51.0-r2")

    def test_unknown_engines_fail(self):
        with self.assertRaises(plan.PlanError):
            plan.plan_revision({}, "0.51.0", "gecko", "a")

    def test_cli_refuses_chromium_on_stderr(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump([], f)
        self.addCleanup(os.unlink, f.name)
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "revision", "--refs", f.name, "--upstream", "0.51.0",
                              "--engines", "chromium", "--sha", "a"], capture_output=True, text=True)
        self.assertEqual(out.returncode, 1)
        self.assertEqual(out.stdout, "")
        self.assertIn("chromium isn't released", out.stderr)

    def test_cli_reads_matching_refs_and_skips_annotated_tags(self):
        refs = [{"ref": "refs/tags/v0.51.0-r1-webkit", "object": {"sha": "e823", "type": "commit"}},
                {"ref": "refs/tags/v0.51.0-r2-webkit", "object": {"sha": "e823", "type": "tag"}}]
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(refs, f)
        self.addCleanup(os.unlink, f.name)
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "revision", "--refs", f.name, "--upstream", "0.51.0",
                              "--engines", "webkit", "--sha", "e823"], check=True, capture_output=True, text=True)
        self.assertEqual(out.stdout.strip(), "0.51.0-r3")


if __name__ == "__main__":
    unittest.main()
