#!/usr/bin/env python3
"""The upstream Yab version the checked-out code contains: the contents of VERSION.

usage: python3 -I scripts/fork/upstream-version.py [--version-file VERSION]
"""
import argparse
import re
import sys

VERSION = re.compile(r"\d+(\.\d+)+")


def parse(version):
    return tuple(int(part) for part in version.split("."))


def main():
    args = argparse.ArgumentParser()
    args.add_argument("--version-file", default="VERSION")
    opts = args.parse_args()
    try:
        with open(opts.version_file, encoding="utf-8") as f:
            version = f.read().strip()
    except OSError as error:
        print(f"upstream-version: can't read {opts.version_file}: {error}", file=sys.stderr)
        return 1
    if not VERSION.fullmatch(version):
        print(f"upstream-version: {version!r} in {opts.version_file} isn't a version", file=sys.stderr)
        return 1
    print(f"upstream-version: {version} from {opts.version_file}", file=sys.stderr)
    print(version)
    return 0


if __name__ == "__main__":
    sys.exit(main())
