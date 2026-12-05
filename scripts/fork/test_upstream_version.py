#!/usr/bin/env python3
"""upstream-version.py against VERSION files in a temp dir.

usage: python3 -I scripts/fork/test_upstream_version.py
"""
import importlib.util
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
        public = {name for name in dir(module) if not name.startswith("_")}
        self.assertEqual(public, {"argparse", "re", "sys", "parse", "main", "VERSION"})

    def test_parse_orders_numerically(self):
        self.assertLess(module.parse("0.9.0"), module.parse("0.10.0"))
        self.assertLess(module.parse("0.57.0"), module.parse("0.57.1"))
        self.assertEqual(module.parse("0.58.0"), (0, 58, 0))

    def test_version_matches_only_a_whole_dotted_version(self):
        for good in ("0.57.0", "1.2", "0.57.0.1"):
            self.assertTrue(module.VERSION.fullmatch(good), good)
        for bad in ("", "0", "0.57.0-r1", "v0.57.0", "0.57.0\n", "0..1"):
            self.assertFalse(module.VERSION.fullmatch(bad), bad)


if __name__ == "__main__":
    unittest.main()
