#!/usr/bin/env python3
"""The upstream Yab version a commit contains: the higher of its VERSION and the newest mapped release it holds.

usage: python3 -I scripts/fork/upstream-version.py [--commit REV] [--version-file FILE] [--map FILE]
"""
import argparse
import re
import subprocess
import sys

VERSION = re.compile(r"\d+(\.\d+)+")
MAP_PATH = "scripts/fork/upstream-versions.txt"
MAP_LINE = re.compile(r"((?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}) ([0-9a-f]{40})")


class VersionError(Exception):
    pass


def parse(version):
    return tuple(int(part) for part in version.split("."))


def parse_map(text):
    """[(version, sha)] of the map's lines, versions strictly ascending; ValueError on anything else."""
    entries = []
    lines = text.split("\n")
    if lines[-1] == "":
        lines.pop()
    for number, line in enumerate(lines, 1):
        match = MAP_LINE.fullmatch(line)
        if not match:
            raise ValueError(f"line {number} isn't 'X.Y.Z <full sha>'")
        if entries and parse(match[1]) <= parse(entries[-1][0]):
            raise ValueError(f"line {number} isn't above the line before it")
        entries.append((match[1], match[2]))
    return entries


def baseline(label, code):
    """A release's upstream version: the lower of its tag's label and what its code computes."""
    return label if code is None else min(label, code, key=parse)


def git(*args, cwd=None, ok=(0,)):
    done = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, errors="replace")
    if done.returncode not in ok:
        raise VersionError(f"git {args[0]} failed: {done.stderr.strip()}")
    return done


def resolve(rev, cwd=None):
    done = git("rev-parse", "--verify", "--quiet", "--end-of-options", f"{rev}^{{commit}}", cwd=cwd, ok=(0, 1, 128))
    if done.returncode != 0:
        raise VersionError(f"{rev} isn't a commit")
    return done.stdout.strip()


def file_at(sha, path, cwd=None):
    """The text of `path` in the commit's tree, or None when the tree has no such file."""
    if not git("ls-tree", "--full-tree", sha, "--", path, cwd=cwd).stdout:
        return None
    return git("show", f"{sha}:{path}", cwd=cwd).stdout


def contains(sha, rev, cwd=None):
    """Whether commit `rev` contains `sha`. An object the clone lacks isn't contained."""
    done = git("merge-base", "--is-ancestor", sha, rev, cwd=cwd, ok=(0, 1, 128))
    if done.returncode != 128:
        return done.returncode == 0
    if git("cat-file", "-e", f"{sha}^{{commit}}", cwd=cwd, ok=(0, 1, 128)).returncode != 0:
        return False
    raise VersionError(f"can't tell whether {rev} contains {sha}: {done.stderr.strip()}")


def highest(version, entries, sha, cwd=None):
    """(version, map entry or None): the newest entry `sha` contains, when it is above `version`."""
    if entries and git("rev-parse", "--is-shallow-repository", cwd=cwd).stdout.strip() == "true":
        raise VersionError("a shallow clone can't tell which mapped commits it contains")
    for entry in reversed(entries):
        if parse(entry[0]) <= parse(version):
            break
        if contains(entry[1], sha, cwd):
            return entry[0], entry
    return version, None


def version_file(text, where):
    version = text.strip()
    if not VERSION.fullmatch(version):
        raise VersionError(f"{version!r} in {where} isn't a version")
    return version


def describe(version, entry, floor, rev):
    if entry is None:
        return f"{version} from VERSION"
    return f"{version} from {MAP_PATH} (upstream {entry[1][:12]}, contained by {rev}); VERSION is {floor}"


def version_at(rev, cwd=None, entries=None):
    """(version, source) of commit `rev`, from its own tree's VERSION and map unless `entries` replaces the map."""
    sha = resolve(rev, cwd)
    text = file_at(sha, "VERSION", cwd)
    if text is None:
        raise VersionError(f"{rev} has no VERSION")
    floor = version_file(text, f"{rev}:VERSION")
    if entries is None:
        try:
            entries = parse_map(file_at(sha, MAP_PATH, cwd) or "")
        except ValueError as error:
            raise VersionError(f"{rev}:{MAP_PATH}: {error}") from None
    version, entry = highest(floor, entries, sha, cwd)
    return version, describe(version, entry, floor, rev)


def read(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except (OSError, UnicodeDecodeError) as error:
        raise VersionError(f"can't read {path}: {error}") from None


def from_files(opts):
    """(version, source) when --version-file or --map replaces part of the commit's tree."""
    if opts.version_file:
        floor = version_file(read(opts.version_file), opts.version_file)
        if not opts.map:
            return floor, f"{floor} from {opts.version_file}"
    else:
        floor = version_file(file_at(resolve(opts.commit), "VERSION") or "", f"{opts.commit}:VERSION")
    try:
        entries = parse_map(read(opts.map)) if opts.map else []
    except ValueError as error:
        raise VersionError(f"{opts.map}: {error}") from None
    version, entry = highest(floor, entries, resolve(opts.commit))
    return version, describe(version, entry, floor, opts.commit)


def main():
    args = argparse.ArgumentParser()
    args.add_argument("--commit", default="HEAD")
    args.add_argument("--version-file", help="read VERSION from FILE; alone, no map is applied")
    args.add_argument("--map", help="read the version map from FILE")
    opts = args.parse_args()
    try:
        version, source = from_files(opts) if opts.version_file or opts.map else version_at(opts.commit)
    except VersionError as error:
        print(f"upstream-version: {error}", file=sys.stderr)
        return 1
    print(f"upstream-version: {source}", file=sys.stderr)
    print(version)
    return 0


if __name__ == "__main__":
    sys.exit(main())
