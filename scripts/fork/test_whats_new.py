#!/usr/bin/env python3
"""whats-new.py against a fixture upstream feed, a fixture pull request list and a scratch git repo.

usage: python3 -I scripts/fork/test_whats_new.py
"""
import argparse
import contextlib
from html.parser import HTMLParser
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "whats-new.py"
FIXTURES = HERE / "fixtures" / "whats-new"
spec = importlib.util.spec_from_file_location("whats_new", SCRIPT)
wn = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wn)

FEED = str(FIXTURES / "feed.xml")
PRS = json.loads((FIXTURES / "prs.json").read_text())
SITE = "https://example.github.io/yab"


class FakeSource:
    """Tags that are all ancestors of head and unordered, unless `at` (tags at head) and `order` (tags oldest first) say."""

    def __init__(self, pulls=(), tags=(), ancestors=None, at=(), order=(), versions=None):
        self.pulls, self._tags, self.versions = list(pulls), list(tags), versions or {}
        self.ancestors = set(tags if ancestors is None else ancestors)
        self.here, self.order = set(at), list(order)

    def tags(self):
        return self._tags

    def is_ancestor(self, tag, head):
        return tag in self.ancestors

    def at(self, tag, head):
        return tag in self.here

    def precedes(self, tag, other):
        return tag in self.order and other in self.order and self.order.index(tag) < self.order.index(other)

    def version_at(self, tag):
        return self.versions.get(tag)

    def pulls_between(self, prev, head):
        return self.pulls


class RangeSource:
    """A fake with a history: pull requests per (previous tag, head) range, commits per tag, builds per release."""

    def __init__(self, tags, commits, builds, pulls, ancestors=None, order=None, versions=None):
        self._tags, self.commits, self.builds, self.ranges = list(tags), commits, builds, pulls
        self.versions = versions or {}
        # Commits oldest first; by default their letters, which is how SHA below names them.
        self.order = order or sorted(set(commits.values()))
        self.ancestors = set(tags if ancestors is None else ancestors)
        self.calls = []

    def tags(self):
        return self._tags

    def is_ancestor(self, tag, head):
        # A head that isn't a known commit, like "HEAD", is the newest.
        return tag in self.ancestors and (head not in self.order
                                          or self.order.index(self.commits[tag]) <= self.order.index(head))

    def at(self, tag, head):
        return self.commits[tag] == head

    def precedes(self, tag, other):
        return self.order.index(self.commits[tag]) < self.order.index(self.commits[other])

    def pulls_between(self, prev, head):
        self.calls.append((prev, head))
        # Like git: no commits between a tag and its own commit.
        return [] if self.commits.get(prev) == head else self.ranges.get((prev, head), [])

    def commit(self, tag):
        return self.commits[tag]

    def version_at(self, tag):
        return self.versions.get(tag)

    def release_builds(self):
        return self.builds


def opts(**kw):
    base = dict(version="0.52.0-r3", upstream="0.52.0", head="a" * 40, repo="Serubin/yab", site=SITE,
                date="2026-11-23", prev_tag="v0.50.2-r1", feed=FEED)
    return argparse.Namespace(**(base | kw))


def entry(**kw):
    source = FakeSource(kw.pop("pulls", PRS))
    with contextlib.redirect_stderr(io.StringIO()):
        return wn.build_entry(opts(**kw), source)


def cli(*args):
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, text=True)


class Tags(HTMLParser):
    def __init__(self, text):
        super().__init__()
        self.found = []
        self.feed(text)

    def handle_starttag(self, tag, attrs):
        self.found.append((tag, dict(attrs)))

    def has(self, tag, **attrs):
        return any(t == tag and all(a.get(k) == v for k, v in attrs.items()) for t, a in self.found)


class Notes(unittest.TestCase):
    def test_two_upstream_entries_and_the_kept_pull_requests_in_merge_order(self):
        e = entry()
        self.assertEqual([u["minor"] for u in e["upstream"]["entries"]], ["0.52", "0.51"])
        self.assertEqual([p["number"] for p in e["prs"]], [101, 102, 106])
        newest = e["upstream"]["entries"][0]
        self.assertEqual(newest["counts"], [{"name": "added", "count": 2}, {"name": "fixed", "count": 3}])
        self.assertEqual(newest["link"], "https://yetanotherbrowser.com/changelog/0.52")
        text = wn.render_markdown(e)
        self.assertIn("2 added, 3 fixed", text)
        self.assertIn("[Read Yab 0.52 notes](https://yetanotherbrowser.com/changelog/0.52)", text)
        self.assertIn("Based on Yab, by Serafim Korablev.", text)
        self.assertLess(text.index("Pane changes"), text.index("Keep a tab"))
        self.assertLess(text.index("Keep a tab"), text.index("Normalize"))

    def test_the_summary_comes_only_from_what_changes(self):
        by = {p["number"]: p["summary"] for p in entry()["prs"]}
        self.assertEqual(by[101], "A tab now keeps its scroll position across a reload, as Safari does.")
        self.assertIsNone(by[102])
        self.assertEqual(by[106], "Handles <b>markup</b> and thanks @octocat for the link.")

    def test_summary_is_capped_on_a_word_boundary(self):
        long = "## What changes\n\n" + " ".join(["word"] * 100) + "."
        text = wn.summary(long)
        self.assertLessEqual(len(text), wn.SUMMARY_MAX)
        self.assertTrue(text.endswith("word..."))

    def test_no_fork_pull_requests_leaves_the_section_out(self):
        e = entry(pulls=[PRS[2], PRS[3], PRS[4]])
        self.assertEqual(e["prs"], [])
        self.assertNotIn("Pane changes", wn.render_markdown(e))
        self.assertNotIn("Pane changes", wn.render_page([e], SITE, "Serubin/yab"))

    def test_missing_upstream_entry_falls_back_to_a_line_and_a_warning(self):
        result = cli("notes", "--version", "0.53.0-r1", "--upstream", "0.53.0", "--head", "a" * 40,
                     "--repo", "Serubin/yab", "--site", SITE, "--date", "2026-11-23", "--prev-tag", "v0.52.0-r2",
                     "--feed", FEED, "--prs", str(FIXTURES / "prs.json"), "--out", self.out())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::warning::", result.stderr)
        text = Path(self.out(), "notes.md").read_text()
        self.assertIn("Based on upstream Yab 0.53.0, by Serafim Korablev. Its notes: "
                      "[yetanotherbrowser.com/changelog](https://yetanotherbrowser.com/changelog).", text)
        self.assertNotIn("Read Yab", text)
        self.assertTrue(json.loads(Path(self.out(), "entry.json").read_text())["upstream"]["missing"])

    def test_notes_writes_the_build_number_and_refuses_a_bad_one(self):
        args = ["notes", "--version", "0.57.0-r1", "--upstream", "0.57.0", "--head", "a" * 40, "--repo", "Serubin/yab",
                "--site", SITE, "--date", "2026-12-05", "--prev-tag", "v0.52.0-r2", "--feed", FEED,
                "--prs", str(FIXTURES / "prs.json"), "--out", self.out()]
        result = cli(*args, "--build", "202612051200")
        self.assertEqual(result.returncode, 0, result.stderr)
        written = json.loads(Path(self.out(), "entry.json").read_text())
        self.assertEqual(written["build"], "202612051200")
        wn.validate(written)
        self.assertEqual(cli(*args, "--build", "2026").returncode, 1)
        self.assertNotIn("build", entry())

    def test_unreachable_feed_is_the_same_fallback(self):
        e = entry(feed=str(FIXTURES / "no-such-feed.xml"))
        self.assertTrue(e["upstream"]["missing"])
        self.assertEqual(e["upstream"]["entries"], [])
        self.assertIn("Its notes:", wn.render_markdown(e))
        self.assertEqual(len(e["prs"]), 3)

    def test_same_upstream_as_the_previous_tag_says_unchanged(self):
        e = entry(prev_tag="v0.52.0-r2")
        self.assertEqual(e["upstream"]["unchanged_since"], "v0.52.0-r2")
        self.assertEqual([u["minor"] for u in e["upstream"]["entries"]], ["0.52"])
        self.assertIn("Upstream Yab 0.52.0, unchanged since Pane 0.52.0-r2.", wn.render_markdown(e))

    def test_a_newer_build_of_the_same_minor_shows_that_minors_entry(self):
        e = entry(upstream="0.52.1", prev_tag="v0.52.0-r2")
        self.assertIsNone(e["upstream"]["unchanged_since"])
        self.assertEqual([u["minor"] for u in e["upstream"]["entries"]], ["0.52"])

    def test_a_prerelease_version_gets_notes_too(self):
        e = entry(version="0.52.0-dev.202611231200", prev_tag="v0.52.0-r2")
        self.assertEqual(e["tag"], "v0.52.0-dev.202611231200")
        self.assertIn("Upstream Yab", wn.render_markdown(e))

    def test_the_first_release_shows_only_the_current_upstream_entry(self):
        e = entry(prev_tag=None)
        self.assertEqual([u["minor"] for u in e["upstream"]["entries"]], ["0.52"])
        self.assertIsNone(e["prev_tag"])
        self.assertEqual(e["prs"], [])

    def test_filtering(self):
        numbers = [p["number"] for p in wn.fork_prs(PRS, "Serubin/yab")]
        self.assertEqual(numbers, [101, 102, 106])
        for number in (103, 104, 105, 107, 108):
            self.assertNotIn(number, numbers)
        self.assertEqual({e["minor"] for e in entry()["upstream"]["entries"]}, {"0.52", "0.51"})
        self.assertFalse(any("iPhone" in e["title"] for e in wn.upstream_entries(Path(FEED).read_text())))

    def test_untrusted_text_is_escaped_and_foreign_urls_are_dropped(self):
        e = entry()
        text, page = wn.render_markdown(e), wn.render_page([e], SITE, "Serubin/yab")
        self.assertNotIn("<script>", page)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", page)
        self.assertIn("@&#8203;octocat", text)
        self.assertIsNone(re.search(r"@\w", text))
        self.assertIn("\\<script\\>", text)
        self.assertNotIn("evil.example", text + page)
        hostile = json.loads(json.dumps(e))
        hostile["prs"][0]["url"] = "http://evil.example/pull/1"
        hostile["upstream"]["entries"][0]["link"] = "https://evil.example/changelog/0.52"
        for rendered in (wn.render_markdown(hostile), wn.render_page([hostile], SITE, "Serubin/yab")):
            self.assertNotIn("evil.example", rendered)

    def test_another_repos_pull_request_url_is_dropped(self):
        e = entry()
        e["prs"][0]["url"] = "https://github.com/someone/else/pull/101"
        for rendered in (wn.render_markdown(e), wn.render_page([e], SITE, "Serubin/yab")):
            self.assertNotIn("someone/else", rendered)
        self.assertIn("https://github.com/Serubin/yab/pull/102", wn.render_markdown(entry()))

    def test_character_references_cannot_smuggle_a_mention(self):
        pulls = [dict(PRS[0], number=202, title="fix: thanks &#64;octocat and &#x40;octocat or a&#64;example.com",
                      body="## What changes\n\nCredits &#64;octocat.")]
        text = wn.render_markdown(entry(pulls=pulls))
        self.assertIn("\\&#64;octocat", text)
        self.assertIn("\\&#x40;octocat", text)
        self.assertNotRegex(re.sub(r"\\&#", "", text), r"&#(64|x40);")

    def test_bare_urls_in_titles_and_summaries_are_not_autolinked(self):
        pulls = [dict(PRS[0], number=201, title="fix: see https://evil.example/x and www.evil.example",
                      body="## What changes\n\nMirrors http://evil.example/y for ftp://evil.example and a@evil.example.")]
        text = wn.render_markdown(entry(pulls=pulls))
        prose = re.sub(r"\]\([^)]*\)", "]", text)
        self.assertIsNone(re.search(r"(?i)\b(https?|ftp)://|\bwww\.|@\w", prose))
        self.assertIn("evil.example", text)

    def test_feed_links_outside_upstream_fall_back_to_its_changelog(self):
        feed = Path(FEED).read_text().replace("https://yetanotherbrowser.com/changelog/0.52<",
                                              "https://evil.example/0.52<", 1)
        self.assertEqual(wn.upstream_entries(feed)[0]["link"], "https://yetanotherbrowser.com/changelog")

    def test_a_pull_request_title_is_shown_as_is(self):
        self.assertEqual(entry()["prs"][0]["title"], "feat(tabs): Keep a tab's scroll position")

    def test_our_own_strings_have_no_em_dash(self):
        self.assertNotIn(chr(0x2014), SCRIPT.read_text())
        self.assertNotIn(chr(0x2014), Path(__file__).read_text())

    def out(self):
        if not hasattr(self, "_out"):
            tmp = tempfile.TemporaryDirectory()
            self.addCleanup(tmp.cleanup)
            self._out = tmp.name
        return self._out


class PreviousTag(unittest.TestCase):
    def test_skips_own_tags_and_orders_r10_above_r9(self):
        tags = ["v0.52.0-r3", "v0.52.0-r3-webkit", "v0.52.0-r9", "v0.52.0-r10-webkit", "v0.52.0-r10", "v0.51.0-r40",
                "v0.47.19-202611191115", "v0.52.0-dev.202611230032-webkit", "not-a-tag"]
        self.assertEqual(wn.previous_tag(FakeSource(tags=tags), "0.52.0-r11", "head"), "v0.52.0-r10")
        self.assertEqual(wn.previous_tag(FakeSource(tags=tags), "0.52.0-r10", "head"), "v0.52.0-r9")

    def test_a_dev_version_follows_the_newest_release(self):
        self.assertEqual(wn.previous_tag(FakeSource(tags=["v0.51.0-r2", "v0.52.0-r1"]), "0.52.0-dev.1", "h"),
                         "v0.52.0-r1")

    def test_none_when_there_is_no_earlier_release(self):
        self.assertIsNone(wn.previous_tag(FakeSource(tags=["v0.52.0-r1"]), "0.52.0-r1", "head"))
        self.assertIsNone(wn.previous_tag(FakeSource(), "0.52.0-r1", "head"))

    def test_against_a_scratch_git_repo(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env |= {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=tmp.name, env=env, check=True,
                                  capture_output=True, text=True).stdout.strip()

        def commit(name):
            Path(tmp.name, name).write_text(name)
            git("add", name)
            git("commit", "-q", "-m", name)
            return git("rev-parse", "HEAD")

        git("init", "-q", "-b", "canary")
        git("tag", "v0.51.0-r9", commit("one"))
        git("tag", "v0.51.0-r10", commit("two"))
        git("checkout", "-q", "-b", "side")
        git("tag", "v0.51.0-r11", commit("side"))
        git("checkout", "-q", "canary")
        head = commit("three")
        git("tag", "v0.52.0-r1", head)
        git("tag", "v0.52.0-r1-webkit", head)
        source = wn.Source("Serubin/yab", cwd=tmp.name)
        self.assertEqual(wn.previous_tag(source, "0.52.0-r1", head), "v0.51.0-r10")
        self.assertEqual(wn.previous_tag(source, "0.52.0-r2", head), "v0.52.0-r1")


class NonMonotonicVersions(unittest.TestCase):
    """The newest release is the latest in history even when its version is lower."""

    TAGS = ["v0.56.1-r1", "v0.58.0-r1-webkit", "v0.58.0-r2-webkit", "v0.59.0-r1-webkit"]
    COMMITS = {"v0.56.1-r1": "a", "v0.58.0-r1-webkit": "b", "v0.58.0-r2-webkit": "c", "v0.59.0-r1-webkit": "c"}

    def source(self):
        return RangeSource(self.TAGS, self.COMMITS, {}, {})

    def test_a_lower_version_follows_the_newest_release_in_history(self):
        self.assertEqual(wn.previous_tag(self.source(), "0.57.0-r1", "d"), "v0.59.0-r1-webkit")

    def test_a_backfilled_entry_skips_a_later_release_of_the_same_tree(self):
        self.assertEqual(wn.previous_tag(self.source(), "0.58.0-r2", "c", backfill=True), "v0.58.0-r1-webkit")
        self.assertEqual(wn.previous_tag(self.source(), "0.59.0-r1", "c", backfill=True), "v0.58.0-r2-webkit")

    def test_a_live_release_counts_a_higher_version_at_its_own_commit(self):
        self.assertEqual(wn.previous_tag(self.source(), "0.57.0-r1", "c"), "v0.59.0-r1-webkit")
        self.assertEqual(wn.previous_tag(self.source(), "0.58.0-r2", "c"), "v0.59.0-r1-webkit")

    def test_a_tag_ahead_of_the_history_is_not_an_ancestor_so_it_is_not_picked(self):
        source = RangeSource(self.TAGS, self.COMMITS, {}, {}, ancestors=self.TAGS[:2])
        self.assertEqual(wn.previous_tag(source, "0.57.0-r1", "d"), "v0.58.0-r1-webkit")

    def test_against_a_scratch_git_repo(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env |= {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=tmp.name, env=env, check=True,
                                  capture_output=True, text=True).stdout.strip()

        def commit(name):
            Path(tmp.name, name).write_text(name)
            git("add", name)
            git("commit", "-q", "-m", name)
            return git("rev-parse", "HEAD")

        git("init", "-q", "-b", "canary")
        git("tag", "v0.56.1-r1", commit("one"))
        git("tag", "v0.58.0-r1-webkit", commit("two"))
        mislabelled = commit("three")
        git("tag", "v0.58.0-r2-webkit", mislabelled)
        git("tag", "v0.59.0-r1-webkit", mislabelled)
        head = commit("four")
        source = wn.Source("Serubin/yab", cwd=tmp.name)
        self.assertEqual(wn.previous_tag(source, "0.57.0-r1", head), "v0.59.0-r1-webkit")
        self.assertEqual(wn.previous_tag(source, "0.58.0-r2", mislabelled, backfill=True), "v0.58.0-r1-webkit")
        self.assertEqual(wn.previous_tag(source, "0.57.0-r1", mislabelled), "v0.59.0-r1-webkit")
        self.assertTrue(source.at("v0.59.0-r1-webkit", mislabelled))
        self.assertFalse(source.at("v0.59.0-r1-webkit", head))
        self.assertTrue(source.precedes("v0.58.0-r1-webkit", "v0.59.0-r1-webkit"))
        self.assertFalse(source.precedes("v0.58.0-r2-webkit", "v0.59.0-r1-webkit"))


class CodeUpstream(unittest.TestCase):
    """A tag labelled ahead of its code: the previous upstream is VERSION at its commit."""

    def entry(self, versions, upstream, tag="v0.58.0-r1-webkit"):
        source = RangeSource([tag], {tag: "a"}, {}, {}, versions=versions)
        with contextlib.redirect_stderr(io.StringIO()):
            return wn.build_entry(opts(version="0.58.0-r2", upstream=upstream, head="b", prev_tag=tag, feed=FEED),
                                  source)

    def test_the_label_ahead_of_its_code_does_not_say_unchanged(self):
        e = self.entry({"v0.52.0-r1-webkit": "0.51.0"}, upstream="0.52.0", tag="v0.52.0-r1-webkit")
        self.assertIsNone(e["upstream"]["unchanged_since"])
        self.assertEqual([u["minor"] for u in e["upstream"]["entries"]], ["0.52"])

    def test_a_release_whose_code_is_the_same_upstream_says_unchanged(self):
        e = self.entry({"v0.58.0-r1-webkit": "0.52.0"}, upstream="0.52.0")
        self.assertEqual(e["upstream"]["unchanged_since"], "v0.58.0-r1-webkit")

    def test_the_label_is_used_when_version_cannot_be_read(self):
        e = self.entry({}, upstream="0.52.0", tag="v0.52.0-r1-webkit")
        self.assertEqual(e["upstream"]["unchanged_since"], "v0.52.0-r1-webkit")

    def test_a_label_behind_its_code_is_the_previous_upstream(self):
        tag = "v0.59.0-r3-webkit"
        source = RangeSource([tag], {tag: "a"}, {}, {}, versions={tag: "0.60.0"})
        self.assertEqual(wn.tag_code_upstream(source, tag), "0.59.0")
        feed = str(Path(__file__).with_name("fixtures") / "changelog" / "feed.xml")
        with contextlib.redirect_stderr(io.StringIO()):
            e = wn.build_entry(opts(version="0.60.0-r1", upstream="0.60.0", head="b", prev_tag=tag, feed=feed), source)
        self.assertIsNone(e["upstream"]["unchanged_since"])
        self.assertEqual([u["minor"] for u in e["upstream"]["entries"]], ["0.60"])

    def test_against_a_scratch_git_repo(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env |= {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=tmp.name, env=env, check=True,
                                  capture_output=True, text=True).stdout.strip()

        def commit(name, version=None):
            Path(tmp.name, name).write_text(name)
            if version is not None:
                Path(tmp.name, "VERSION").write_text(version)
            git("add", "-A")
            git("commit", "-q", "-m", name)

        git("init", "-q", "-b", "canary")
        commit("one")
        git("tag", "v0.58.0-r1", "HEAD")
        commit("two", "not a version\n")
        git("tag", "v0.58.0-r2", "HEAD")
        commit("three", "0.57.0\n")
        git("tag", "v0.59.0-r1", "HEAD")
        source = wn.Source("Serubin/yab", cwd=tmp.name)
        self.assertIsNone(source.version_at("v0.58.0-r1"))
        self.assertIsNone(source.version_at("v0.58.0-r2"))
        self.assertEqual(source.version_at("v0.59.0-r1"), "0.57.0")


SHA = {name: name * 40 for name in "abcdef"}
HISTORY = ["v0.50.2-r1", "v0.50.2-r1-webkit", "v0.51.0-r1-webkit", "v0.51.0-r2", "v0.51.0-r2-webkit",
           "v0.52.0-r1", "v0.52.0-r1-webkit", "v0.52.0-r2", "v0.53.0-r1",
           "v0.47.19-202611191115", "v0.52.0-dev.202611230032-webkit", "cef-patched-1"]
COMMITS = {"v0.50.2-r1": SHA["a"], "v0.50.2-r1-webkit": SHA["a"], "v0.51.0-r1-webkit": SHA["b"],
           "v0.51.0-r2": SHA["c"], "v0.51.0-r2-webkit": SHA["c"], "v0.52.0-r1": SHA["d"],
           "v0.52.0-r1-webkit": SHA["d"], "v0.52.0-r2": SHA["d"], "v0.53.0-r1": SHA["e"]}
BUILDS = {"v0.50.2-r1": "202611200233", "v0.51.0-r1-webkit": "202611202204", "v0.51.0-r2-webkit": "202611210836",
          "v0.51.0-r2": "202611210836", "v0.52.0-r1": "202611221954", "v0.52.0-r1-webkit": "202611221954",
          "v0.52.0-r2": "202611230931", "v0.53.0-r1": "202611241806"}
RANGES = {("v0.50.2-r1", SHA["b"]): [PRS[0], PRS[2]],
          ("v0.51.0-r1-webkit", SHA["c"]): [PRS[1]],
          ("v0.51.0-r2", SHA["d"]): [PRS[5]],
          ("v0.52.0-r1", SHA["d"]): [PRS[0]],
          ("v0.52.0-r2", SHA["e"]): [PRS[1], PRS[5]]}


def history(**kw):
    base = dict(tags=HISTORY, commits=COMMITS, builds=BUILDS, pulls=RANGES)
    return RangeSource(**(base | kw))


def backfill(source=None, live=(), head="HEAD", feed=FEED):
    with contextlib.redirect_stderr(io.StringIO()):
        return wn.backfill_entries(source or history(), head, "Serubin/yab", SITE, wn.feed_entries(feed), live)


class Backfill(unittest.TestCase):
    def test_one_entry_per_version_for_both_flavors_and_a_webkit_only_one_newest_first(self):
        made = backfill()
        self.assertEqual([e["version"] for e in made],
                         ["0.53.0-r1", "0.52.0-r2", "0.52.0-r1", "0.51.0-r2", "0.51.0-r1", "0.50.2-r1"])
        by = {e["version"]: e for e in made}
        self.assertEqual({v: e["prev_tag"] for v, e in by.items()},
                         {"0.53.0-r1": "v0.52.0-r2", "0.52.0-r2": "v0.52.0-r1", "0.52.0-r1": "v0.51.0-r2",
                          "0.51.0-r2": "v0.51.0-r1-webkit", "0.51.0-r1": "v0.50.2-r1", "0.50.2-r1": None})
        self.assertEqual({v: [p["number"] for p in e["prs"]] for v, e in by.items()},
                         {"0.53.0-r1": [102, 106], "0.52.0-r2": [], "0.52.0-r1": [106], "0.51.0-r2": [102],
                          "0.51.0-r1": [101], "0.50.2-r1": []})
        self.assertEqual({v: e["date"] for v, e in by.items()},
                         {"0.53.0-r1": "2026-11-24", "0.52.0-r2": "2026-11-23", "0.52.0-r1": "2026-11-22",
                          "0.51.0-r2": "2026-11-21", "0.51.0-r1": "2026-11-20", "0.50.2-r1": "2026-11-20"})
        self.assertEqual(by["0.51.0-r1"]["tag"], "v0.51.0-r1")
        self.assertEqual(by["0.51.0-r2"]["head"], "c" * 7)
        self.assertEqual(by["0.51.0-r2"]["url"], f"{SITE}/pane/whats-new/#v0.51.0-r2")

    def test_each_entry_is_what_the_release_would_have_built(self):
        by = {e["version"]: e for e in backfill()}
        with contextlib.redirect_stderr(io.StringIO()):
            live = wn.build_entry(opts(version="0.51.0-r2", upstream="0.51.0", head=SHA["c"], date="2026-11-21",
                                       build=BUILDS["v0.51.0-r2"], prev_tag="auto"), history())
        self.assertEqual(by["0.51.0-r2"], live)

    def test_the_first_tag_has_no_previous_tag_and_shows_only_the_current_upstream(self):
        first = backfill()[-1]
        self.assertEqual(first["version"], "0.50.2-r1")
        self.assertIsNone(first["prev_tag"])
        self.assertEqual(first["prs"], [])
        self.assertEqual([u["minor"] for u in first["upstream"]["entries"]], ["0.50"])
        self.assertIsNone(first["upstream"]["unchanged_since"])

    def test_a_version_at_the_previous_versions_commit_has_no_changes_and_says_unchanged(self):
        source = history()
        by = {e["version"]: e for e in backfill(source)}
        self.assertEqual(by["0.52.0-r2"]["prs"], [])
        self.assertEqual(by["0.52.0-r2"]["upstream"]["unchanged_since"], "v0.52.0-r1")
        self.assertIn("unchanged since Pane 0.52.0-r1", wn.render_markdown(by["0.52.0-r2"]))
        self.assertIsNotNone(by["0.52.0-r1"]["upstream"]["entries"])

    def test_an_upstream_minor_missing_from_the_feed_falls_back_like_a_live_release(self):
        by = {e["version"]: e for e in backfill()}
        self.assertTrue(by["0.53.0-r1"]["upstream"]["missing"])
        self.assertEqual(by["0.53.0-r1"]["upstream"]["entries"], [])
        self.assertIn("Its notes:", wn.render_markdown(by["0.53.0-r1"]))
        gone = {e["version"]: e for e in backfill(feed=str(FIXTURES / "no-such-feed.xml"))}
        self.assertTrue(all(e["upstream"]["missing"] for e in gone.values()))
        self.assertEqual([p["number"] for p in gone["0.51.0-r2"]["prs"]], [102])

    def test_live_versions_are_not_rebuilt(self):
        source = history()
        made = backfill(source, live=["0.52.0-r2", "0.53.0-r1"])
        self.assertEqual([e["version"] for e in made], ["0.52.0-r1", "0.51.0-r2", "0.51.0-r1", "0.50.2-r1"])
        self.assertNotIn(("v0.52.0-r2", SHA["e"]), source.calls)
        self.assertNotIn(("v0.52.0-r1", SHA["d"]), source.calls)

    def test_only_ancestors_of_head_count(self):
        source = history(ancestors=[t for t in HISTORY if t != "v0.53.0-r1"])
        self.assertNotIn("0.53.0-r1", [e["version"] for e in backfill(source)])

    def test_twin_tags_at_different_commits_raise(self):
        source = history(commits=COMMITS | {"v0.51.0-r2-webkit": SHA["f"]})
        with self.assertRaisesRegex(wn.NotesError, "0.51.0-r2.*different commits"):
            backfill(source)

    def test_a_version_without_a_build_number_raises_rather_than_inventing_a_date(self):
        source = history(builds={k: v for k, v in BUILDS.items() if "0.51.0-r1" not in k})
        with self.assertRaisesRegex(wn.NotesError, "0.51.0-r1"):
            backfill(source)
        with self.assertRaisesRegex(wn.NotesError, "isn't a date"):
            backfill(history(builds=BUILDS | {"v0.50.2-r1": "202613400233"}))

    def test_the_build_number_comes_only_from_the_release_steps_last_line(self):
        body = ("- fix: tell me about build 999999999999. now (#1)\n\nUpstream Yab 0.52.0, build 111111111111. Built from"
                " `x`.\n\nUpstream Yab 0.52.0, build 202611240553. Built from `canary` at abc. Signed and notarized.\n")
        lines = "\n".join(json.dumps(r) for r in [
            {"tag_name": "v0.52.0-r4", "body": body}, {"tag_name": "v0.52.0-r3", "body": "no footer, build 202611240553."},
            {"tag_name": "v0.52.0-r2", "body": None}])
        done = subprocess.CompletedProcess([], 0, stdout=lines + "\n")
        with mock.patch.object(wn.subprocess, "run", return_value=done) as run:
            self.assertEqual(wn.Source("Serubin/yab").release_builds(), {"v0.52.0-r4": "202611240553"})
        self.assertIn("--paginate", run.call_args.args[0])

    def test_source_commit_resolves_a_tag_to_its_commit(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env |= {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=tmp.name, env=env, check=True,
                                  capture_output=True, text=True).stdout.strip()

        git("init", "-q", "-b", "canary")
        Path(tmp.name, "f").write_text("f")
        git("add", "f")
        git("commit", "-q", "-m", "f")
        git("tag", "-a", "-m", "annotated", "v0.52.0-r1")
        self.assertEqual(wn.Source("Serubin/yab", cwd=tmp.name).commit("v0.52.0-r1"), git("rev-parse", "HEAD"))


class Merge(unittest.TestCase):
    def test_live_entries_come_through_unchanged_and_the_release_beats_live_beats_seed(self):
        live = [entry(version="0.52.0-r4", date="2026-11-24"), entry(version="0.52.0-r3")]
        before = json.dumps(live)
        seed = [entry(version="0.52.0-r4", date="2020-01-01"), entry(version="0.52.0-r2"), entry(version="0.52.0-r1")]
        release = entry(version="0.52.0-r3", date="2026-11-24")
        merged = wn.merge([release], live, seed)
        self.assertEqual([e["version"] for e in merged], ["0.52.0-r4", "0.52.0-r3", "0.52.0-r2", "0.52.0-r1"])
        self.assertIs(merged[0], live[0])
        self.assertEqual(merged[1]["date"], "2026-11-24")
        self.assertEqual(json.dumps(wn.merge([], live)), before)
        self.assertEqual(wn.merge([], [], [seed[1], dict(seed[1], date="2020-01-01")])[0]["date"], seed[1]["date"])

    def test_backfilled_entries_merge_with_a_live_list_without_touching_it(self):
        live = backfill(live=["0.51.0-r1", "0.50.2-r1", "0.51.0-r2", "0.52.0-r1"])[:2]
        frozen = json.loads(json.dumps(live))
        seed = backfill(live=[e["version"] for e in live])
        merged = wn.merge(live, seed)
        self.assertEqual(len(merged), 6)
        self.assertEqual([e for e in merged if e["version"] in {x["version"] for x in frozen}], frozen)


class Order(unittest.TestCase):
    def test_a_lower_version_released_later_is_listed_first(self):
        old = entry(version="0.59.0-r1", date="2026-11-30", build="202611300100")
        new = entry(version="0.57.0-r1", date="2026-12-05", build="202612051200")
        self.assertEqual([e["version"] for e in wn.merge([old], [new])], ["0.57.0-r1", "0.59.0-r1"])

    def test_the_same_day_goes_by_build(self):
        a = entry(version="0.59.0-r1", date="2026-12-05", build="202612050100")
        b = entry(version="0.57.0-r1", date="2026-12-05", build="202612051200")
        self.assertEqual([e["version"] for e in wn.merge([a, b])], ["0.57.0-r1", "0.59.0-r1"])

    def test_entries_without_a_build_keep_version_order_and_sit_below_a_build_on_the_same_day(self):
        seed = json.loads((HERE / "whats-new-seed.json").read_text())
        self.assertEqual(wn.merge(seed), seed)
        legacy = entry(version="0.59.0-r1", date="2026-12-05")
        new = entry(version="0.57.0-r1", date="2026-12-05", build="202612051200")
        self.assertEqual([e["version"] for e in wn.merge([legacy], [new])], ["0.57.0-r1", "0.59.0-r1"])

    def test_the_build_is_optional_and_twelve_digits(self):
        wn.validate(entry())
        wn.validate(entry(build="202612051200"))
        for bad in ("2026", "2026120512000", "20261205120a", 202612051200, None):
            with self.subTest(build=bad), self.assertRaises(wn.NotesError):
                wn.validate(entry() | {"build": bad})

    def test_backfilled_entries_carry_their_build(self):
        self.assertEqual({e["version"]: e["build"] for e in backfill()}["0.51.0-r2"], "202611210836")


class Layout(unittest.TestCase):
    def entries(self, count=12):
        return [entry(version=f"0.52.0-r{n}") for n in range(count, 0, -1)]

    def test_the_nav_lists_every_version_and_only_the_newest_entries_are_open(self):
        entries = self.entries()
        text = wn.render_page(entries, SITE, "Serubin/yab")
        tags = Tags(text)
        nav = text[text.index("<nav"):text.index("</nav>")]
        for e in entries:
            self.assertIn(f'<a href="#v{e["version"]}">{e["version"]}</a>', nav)
            self.assertTrue(tags.has("article", id=f"v{e['version']}"))
        self.assertEqual(text.count("<article"), 12)
        self.assertEqual(text.count("<details>"), 12 - wn.OPEN_ENTRIES)
        self.assertEqual(text.count("<summary>"), 12 - wn.OPEN_ENTRIES)
        newest = text[text.index('id="v0.52.0-r12"'):text.index('id="v0.52.0-r9"')]
        self.assertNotIn("<details>", newest)
        older = text[text.index('id="v0.52.0-r9"'):]
        self.assertIn("<summary><h2>Pane 0.52.0-r9</h2>", older)
        self.assertRegex(older, r"<span class=\"meta\">2026-11-23, 3 Pane changes, upstream Yab 0\.52\.0</span>")

    def test_a_folded_entry_keeps_the_same_body_and_escaping(self):
        e = entry()
        hostile = json.loads(json.dumps(e))
        hostile["prs"][0]["url"] = "http://evil.example/pull/1"
        text = wn.render_page([e, e, e, dict(hostile, version="0.51.0-r1", tag="v0.51.0-r1")], SITE, "Serubin/yab")
        folded = text[text.index('id="v0.51.0-r1"'):]
        self.assertNotIn("evil.example", folded)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", folded)
        self.assertIn("<h3>Pane changes</h3>", folded)

    def test_a_long_page_still_has_no_script_no_sources_and_the_same_csp(self):
        text = wn.render_page(self.entries(), SITE, "Serubin/yab")
        tags = Tags(text)
        self.assertNotIn("script", [t for t, _ in tags.found])
        self.assertNotIn("<script", text)
        self.assertTrue(tags.has("meta", **{"http-equiv": "Content-Security-Policy", "content":
                        "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'"}))
        for tag, attrs in tags.found:
            self.assertNotIn("src", attrs, tag)
            if attrs.get("href") and tag != "link":
                self.assertTrue(attrs["href"].startswith(("https://", "#")), attrs["href"])
        self.assertNotIn(chr(0x2014), text)


class Seed(unittest.TestCase):
    def test_the_committed_seed_loads_and_every_entry_is_valid_unique_and_newest_first(self):
        seed = json.loads((HERE / "whats-new-seed.json").read_text())
        self.assertIsInstance(seed, list)
        self.assertTrue(seed)
        for e in seed:
            wn.validate(e)
            self.assertEqual(e["tag"], f"v{e['version']}")
            self.assertRegex(e["date"], r"\d{4}-\d\d-\d\d")
        keys = [wn.version_key(e["version"]) for e in seed]
        self.assertEqual(len(set(keys)), len(keys))
        self.assertEqual(keys, sorted(keys, reverse=True))
        self.assertNotIn(chr(0x2014), (HERE / "whats-new-seed.json").read_text(encoding="utf-8"))
        wn.render_page(seed, SITE, "Serubin/yab")


class Page(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)

    def write(self, name, value):
        path = self.dir / name
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return str(path)

    def page(self, e, live=None, seed=None):
        args = ["page", "--entry", self.write("entry.json", e), "--site", SITE, "--out", str(self.dir / "out")]
        if live is not None:
            args += ["--live", self.write("live.json", live)]
        if seed is not None:
            args += ["--seed", self.write("seed.json", seed)]
        return cli(*args)

    def listed(self):
        return [x["version"] for x in json.loads((self.dir / "out" / "entries.json").read_text())]

    def test_merging_keeps_history_replaces_a_version_and_sorts_newest_first(self):
        r9, r10, r3 = entry(version="0.52.0-r9"), entry(version="0.52.0-r10"), entry(version="0.51.0-r3")
        self.assertEqual(self.page(r9).returncode, 0)
        self.assertEqual(self.listed(), ["0.52.0-r9"])
        live = json.loads((self.dir / "out" / "entries.json").read_text())
        self.assertEqual(self.page(r3, live).returncode, 0)
        self.assertEqual(self.listed(), ["0.52.0-r9", "0.51.0-r3"])
        live = json.loads((self.dir / "out" / "entries.json").read_text())
        self.assertEqual(self.page(r10, live).returncode, 0)
        self.assertEqual(self.listed(), ["0.52.0-r10", "0.52.0-r9", "0.51.0-r3"])
        live = json.loads((self.dir / "out" / "entries.json").read_text())
        again = entry(version="0.52.0-r10", date="2026-11-24")
        self.assertEqual(self.page(again, live).returncode, 0)
        self.assertEqual(self.listed(), ["0.52.0-r10", "0.52.0-r9", "0.51.0-r3"])
        self.assertIn("2026-11-24", (self.dir / "out" / "index.html").read_text())
        html = (self.dir / "out" / "index.html").read_text()
        self.assertLess(html.index('id="v0.52.0-r10"'), html.index('id="v0.52.0-r9"'))

    def test_a_malformed_live_copy_fails_and_writes_nothing(self):
        good = entry()
        for live in ({"not": "a list"}, [{"version": "0.52.0-r1"}], [dict(good, version="oops")], ["x"],
                     [dict(good, prs=[{"number": "1"}])]):
            result = self.page(good, live)
            self.assertNotEqual(result.returncode, 0, live)
            self.assertIn("bad entry", result.stderr)
            self.assertFalse((self.dir / "out").exists())
        self.assertNotEqual(cli("page", "--entry", self.write("bad.json", "{"), "--site", SITE,
                                "--out", str(self.dir / "out")).returncode, 0)

    def test_a_seed_fills_in_history_below_live_and_the_release(self):
        live = [entry(version="0.52.0-r3", date="2026-11-23")]
        seed = [entry(version="0.52.0-r3", date="2020-01-01"), entry(version="0.52.0-r2"), entry(version="0.52.0-r1")]
        result = self.page(entry(version="0.52.0-r4"), live, seed)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.listed(), ["0.52.0-r4", "0.52.0-r3", "0.52.0-r2", "0.52.0-r1"])
        kept = {e["version"]: e for e in json.loads((self.dir / "out" / "entries.json").read_text())}
        self.assertEqual(kept["0.52.0-r3"], live[0])
        self.assertNotIn("::warning::", result.stderr)

    def test_a_malformed_seed_warns_and_is_skipped_while_the_page_still_renders(self):
        good = entry(version="0.52.0-r4")
        live = [entry(version="0.52.0-r3")]
        for seed in ({"not": "a list"}, [{"version": "0.52.0-r1"}], ["x"], [dict(good, prs=[{"number": "1"}])],
                     [entry(version="0.52.0-r2"), dict(good, version="oops")], "{"):
            result = self.page(good, live, seed)
            self.assertEqual(result.returncode, 0, (seed, result.stderr))
            self.assertIn("::warning::whats-new: skipping the seed", result.stderr)
            self.assertEqual(self.listed(), ["0.52.0-r4", "0.52.0-r3"])
            self.assertIn('id="v0.52.0-r3"', (self.dir / "out" / "index.html").read_text())

    def test_a_missing_seed_file_is_fine_and_silent(self):
        result = cli("page", "--entry", self.write("entry.json", entry()), "--site", SITE, "--out", str(self.dir / "out"),
                     "--seed", str(self.dir / "no-such-seed.json"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("warning", result.stderr)
        self.assertEqual(self.listed(), ["0.52.0-r3"])

    def relabeled(self, retired, entries=(), live=None, seed=None, release=None):
        args = ["page", "--entry", self.write("entry.json", release or entry(version="0.52.0-r9", head="9" * 40)),
                "--site", SITE, "--out", str(self.dir / "out"),
                "--relabel", self.write("relabel.json", {"retired": retired, "entries": list(entries)})]
        if live is not None:
            args += ["--live", self.write("live.json", live)]
        if seed is not None:
            args += ["--seed", self.write("seed.json", seed)]
        return cli(*args)

    def test_a_retired_version_and_head_is_dropped_from_live_and_from_the_seed(self):
        stale = entry(version="0.58.0-r1", head="3c83496" + "0" * 33)
        keep = entry(version="0.52.0-r2", head="2" * 40)
        result = self.relabeled([{"version": "0.58.0-r1", "head": "3c83496"}], live=[stale, keep], seed=[stale])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.listed(), ["0.52.0-r9", "0.52.0-r2"])

    def test_a_retired_version_at_another_head_is_kept(self):
        later = entry(version="0.58.0-r1", head="b" * 40)
        result = self.relabeled([{"version": "0.58.0-r1", "head": "3c83496"}], live=[later], seed=[later])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.listed(), ["0.58.0-r1", "0.52.0-r9"])

    def test_a_relabel_entry_beats_a_live_entry_of_the_same_version(self):
        old = entry(version="0.57.0-r1", head="e070005" + "0" * 33, prev_tag="v0.59.0-r1-webkit")
        new = dict(old, prev_tag="v0.57.0-r3-webkit")
        result = self.relabeled([{"version": "0.57.0-r1", "head": "e070005"}], [new], live=[old])
        self.assertEqual(result.returncode, 0, result.stderr)
        kept = {e["version"]: e for e in json.loads((self.dir / "out" / "entries.json").read_text())}
        self.assertEqual(kept["0.57.0-r1"]["prev_tag"], "v0.57.0-r3-webkit")

    def test_the_release_entry_is_kept_even_when_it_is_retired(self):
        result = self.relabeled([{"version": "0.52.0-r9", "head": "9" * 7}])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.listed(), ["0.52.0-r9"])

    def test_a_bad_relabel_file_warns_and_the_page_still_builds(self):
        good = entry(version="0.52.0-r4")
        live = [entry(version="0.52.0-r3")]
        item = {"version": "0.52.0-r3", "head": "a" * 7}
        for relabel in ({"not": "a list"}, {"retired": [{"version": "oops", "head": "a" * 7}], "entries": []},
                        {"retired": [{"version": "0.52.0-r3", "head": "xyz"}], "entries": []},
                        {"retired": [item], "entries": [{"version": "0.52.0-r1"}]}, [], "{"):
            args = ["page", "--entry", self.write("entry.json", good), "--site", SITE, "--out", str(self.dir / "out"),
                    "--live", self.write("live.json", live), "--relabel", self.write("relabel.json", relabel)]
            result = cli(*args)
            self.assertEqual(result.returncode, 0, (relabel, result.stderr))
            self.assertIn("::warning::whats-new: skipping the relabel file", result.stderr)
            self.assertEqual(self.listed(), ["0.52.0-r4", "0.52.0-r3"])

    def test_a_missing_relabel_file_is_fine_and_silent(self):
        result = cli("page", "--entry", self.write("entry.json", entry()), "--site", SITE, "--out", str(self.dir / "out"),
                     "--relabel", str(self.dir / "no-such.json"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("warning", result.stderr)

    def test_the_committed_relabel_file_loads_and_retires_what_it_replaces(self):
        retired, entries = wn.load_relabel(str(HERE / "whats-new-relabel.json"))
        self.assertEqual(len(retired), 4)
        self.assertEqual(sorted(e["version"] for e in entries),
                         ["0.47.19-r1", "0.57.0-r1", "0.57.0-r2", "0.57.0-r3"])
        self.assertEqual({e["version"] for e in entries if (wn.version_key(e["version"]), e["head"]) in retired},
                         {"0.57.0-r1"})

    def test_the_page_stands_on_its_own(self):
        text = wn.render_page([entry(), entry(version="0.52.0-r2", prev_tag=None)], SITE, "Serubin/yab")
        tags = Tags(text)
        self.assertTrue(tags.has("html", lang="en"))
        self.assertTrue(tags.has("meta", name="viewport", content="width=device-width, initial-scale=1"))
        self.assertTrue(tags.has("meta", **{"http-equiv": "Content-Security-Policy"}))
        self.assertIn("prefers-color-scheme: dark", text)
        self.assertIn("color-scheme: light dark", text)
        names = [t for t, _ in tags.found]
        self.assertNotIn("script", names)
        self.assertFalse(tags.has("link", rel="stylesheet"))
        self.assertIn("style", names)
        for tag, attrs in tags.found:
            self.assertNotIn("src", attrs, tag)
            for key, value in attrs.items():
                self.assertFalse((value or "").startswith("http:"), (tag, key))
                if key == "href" and tag != "link":
                    self.assertTrue(value.startswith(("https://", "#")), value)
        self.assertEqual(text.count("<article"), 2)
        self.assertNotIn(chr(0x2014), text)


if __name__ == "__main__":
    unittest.main()
