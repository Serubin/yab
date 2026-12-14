#!/usr/bin/env python3
"""upstream-version.py against VERSION files and scratch repos in a temp dir.

usage: python3 -I scripts/fork/test_upstream_version.py
"""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("upstream-version.py")
spec = importlib.util.spec_from_file_location("upstream_version", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class VersionFile(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)

    def run_script(self, text=None, name="VERSION"):
        path = self.dir / name
        if text is not None:
            path.write_text(text)
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "--version-file", str(path)],
                              capture_output=True, text=True)

    def test_prints_the_files_version(self):
        out = self.run_script("0.57.0\n")
        self.assertEqual((out.returncode, out.stdout), (0, "0.57.0\n"))
        self.assertIn("0.57.0 from", out.stderr)

    def test_strips_surrounding_whitespace(self):
        self.assertEqual(self.run_script("  0.57.0 \n\n").stdout, "0.57.0\n")

    def test_refuses_a_bad_file_with_nothing_on_stdout(self):
        for text in ("", "\n", "x.y\n", "0.57\n0.58\n", "0.57.0-dev\n", "v0.57.0\n", "0..1\n"):
            with self.subTest(text=text):
                out = self.run_script(text)
                self.assertEqual((out.returncode, out.stdout), (1, ""))
                self.assertIn("isn't a version", out.stderr)

    def test_refuses_a_missing_file(self):
        out = self.run_script(name="NOPE")
        self.assertEqual((out.returncode, out.stdout), (1, ""))
        self.assertIn("can't read", out.stderr)

    def test_the_checkouts_own_version_is_valid(self):
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "--version-file",
                              str(Path(__file__).resolve().parents[2] / "VERSION")], capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)


class Module(unittest.TestCase):
    def test_it_does_no_network_io(self):
        imported = {value.__name__.split(".")[0] for value in vars(module).values() if isinstance(value, type(sys))}
        self.assertFalse(imported & {"urllib", "http", "socket", "ssl"}, imported)
        self.assertNotRegex(SCRIPT.read_text(), r"(?m)^\s*(import|from)\s+(urllib|http|socket|ssl)\b")

    def test_parse_orders_numerically(self):
        self.assertLess(module.parse("0.9.0"), module.parse("0.10.0"))
        self.assertLess(module.parse("0.57.0"), module.parse("0.57.1"))
        self.assertEqual(module.parse("0.58.0"), (0, 58, 0))

    def test_version_matches_only_a_whole_dotted_version(self):
        for good in ("0.57.0", "1.2", "0.57.0.1"):
            self.assertTrue(module.VERSION.fullmatch(good), good)
        for bad in ("", "0", "0.57.0-r1", "v0.57.0", "0.57.0\n", "0..1"):
            self.assertFalse(module.VERSION.fullmatch(bad), bad)

    def test_baseline_is_the_lower_of_label_and_code(self):
        self.assertEqual(module.baseline("0.59.0", "0.60.0"), "0.59.0")
        self.assertEqual(module.baseline("0.59.0", "0.57.0"), "0.57.0")
        self.assertEqual(module.baseline("0.10.0", "0.9.0"), "0.9.0")
        self.assertEqual(module.baseline("0.59.0", None), "0.59.0")


A, B = "a" * 40, "b" * 40


class Map(unittest.TestCase):
    def test_reads_the_seed_shape(self):
        self.assertEqual(module.parse_map(f"0.9.0 {A}\n0.10.0 {B}\n"), [("0.9.0", A), ("0.10.0", B)])
        self.assertEqual(module.parse_map(f"0.9.0 {A}"), [("0.9.0", A)])
        self.assertEqual(module.parse_map(""), [])

    def test_refuses_anything_else(self):
        for text in (f"0.56 {A}\n", f"0.56.0.1 {A}\n", f"v0.56.0 {A}\n", f"0.56.0 {A[:12]}\n", f"0.56.0 {A.upper()}\n",
                     f"0.56.0  {A}\n", f"0.56.0 {A} \n", f"0.56.0 {A}\r\n", f"0.056.0 {A}\n", f"\u0660.56.0 {A}\n",
                     f"0.56.0 {A}\n\n", "\n", f"# seed\n0.56.0 {A}\n", f"0.56.0 {A}\n0.56.0 {B}\n",
                     f"0.57.0 {A}\n0.56.0 {B}\n"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                module.parse_map(text)


class Scratch(unittest.TestCase):
    """root - one (VERSION 0.1.0) - two - three, with `side` branching off root."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name, "repo")
        self.dir.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")} | {
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t",
            "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
        self.git("init", "-q", "-b", "main")
        self.one = self.commit("VERSION", "0.1.0\n")
        self.git("checkout", "-q", "-b", "side")
        self.side = self.commit("side.txt", "side\n")
        self.git("checkout", "-q", "main")
        self.two = self.commit("two.txt", "two\n")
        self.three = self.commit("three.txt", "three\n")

    def git(self, *args, cwd=None):
        return subprocess.run(["git", *args], cwd=cwd or self.dir, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, path, text):
        file = self.dir / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        self.git("add", path)
        self.git("commit", "-q", "-m", path)
        return self.git("rev-parse", "HEAD")

    def map(self, *lines):
        return self.commit(module.MAP_PATH, "".join(f"{version} {sha}\n" for version, sha in lines))

    def cli(self, *args, cwd=None):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], cwd=cwd or self.dir, env=self.env,
                              capture_output=True, text=True)

    def version(self, rev="HEAD"):
        return module.version_at(rev, cwd=self.dir)[0]

    def test_the_highest_contained_release_wins(self):
        self.map(("0.2.0", self.two), ("0.3.0", self.three))
        out = self.cli()
        self.assertEqual((out.returncode, out.stdout), (0, "0.3.0\n"), out.stderr)
        self.assertEqual(out.stderr, f"upstream-version: 0.3.0 from {module.MAP_PATH} "
                                     f"(upstream {self.three[:12]}, contained by HEAD); VERSION is 0.1.0\n")

    def test_a_release_the_commit_does_not_contain_does_not_count(self):
        self.map(("0.2.0", self.two), ("0.3.0", self.side))
        self.assertEqual(self.version(), "0.2.0")

    def test_a_mapped_commit_the_clone_lacks_is_not_contained(self):
        self.map(("0.2.0", self.two), ("0.3.0", A))
        self.assertEqual(self.version(), "0.2.0")

    def test_version_wins_when_higher_or_equal(self):
        self.commit("VERSION", "0.5.0\n")
        for mapped in ("0.2.0", "0.5.0"):
            self.map((mapped, self.two))
            out = self.cli()
            self.assertEqual((out.stdout, out.stderr), ("0.5.0\n", "upstream-version: 0.5.0 from VERSION\n"))

    def test_each_commit_answers_from_its_own_tree(self):
        first = self.map(("0.2.0", self.two))
        self.map(("0.2.0", self.two), ("0.3.0", self.three))
        self.assertEqual((self.version(first), self.version("HEAD"), self.version(self.three)),
                         ("0.2.0", "0.3.0", "0.1.0"))
        self.assertEqual(self.cli("--commit", first).stdout, "0.2.0\n")

    def test_errors_print_nothing_on_stdout(self):
        bad = self.commit(module.MAP_PATH, "0.2.0 nonsense\n")
        for args in (("--commit", bad), ("--commit", "nope"), ("--commit=--all",)):
            with self.subTest(args=args):
                out = self.cli(*args)
                self.assertEqual((out.returncode, out.stdout), (1, ""), out.stderr)
                self.assertIn("upstream-version:", out.stderr)

    def test_a_shallow_clone_with_a_map_is_an_error(self):
        self.map(("0.2.0", self.two))
        shallow = self.dir.parent / "shallow"
        self.git("clone", "-q", "--depth", "1", self.dir.as_uri(), str(shallow))
        out = self.cli(cwd=shallow)
        self.assertEqual((out.returncode, out.stdout), (1, ""))
        self.assertIn("shallow", out.stderr)

    def test_a_version_file_alone_ignores_the_map_and_with_a_map_takes_the_maximum(self):
        self.map(("0.3.0", self.three))
        self.assertEqual(self.cli("--version-file", "VERSION").stdout, "0.1.0\n")
        both = self.cli("--version-file", "VERSION", "--map", module.MAP_PATH)
        self.assertEqual(both.stdout, "0.3.0\n", both.stderr)
        self.assertEqual(self.cli("--map", module.MAP_PATH, "--commit", self.two).stdout, "0.1.0\n")


class Checkout(unittest.TestCase):
    ROOT = Path(__file__).resolve().parents[2]

    def test_the_checkouts_own_map_parses(self):
        self.assertTrue(module.parse_map((self.ROOT / module.MAP_PATH).read_text()))

    def test_the_checkouts_head_has_a_version(self):
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "--commit", "HEAD"], cwd=self.ROOT,
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)


if __name__ == "__main__":
    unittest.main()
