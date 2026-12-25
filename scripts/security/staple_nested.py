#!/usr/bin/env python3
"""Attach existing notarization tickets to embedded helper apps, inside out.

Run only after Apple's notarization accepted the complete app. This submits
nothing, signs nothing, and never changes entitlements. Frameworks, dylibs and
bare executables are not independently distributable app bundles.
"""
import argparse
from pathlib import Path
import subprocess
import time


def nested_apps(app):
    return sorted((p for p in app.rglob('*.app') if p.is_dir() and not p.is_symlink()),
                  key=lambda p: (-len(p.parts), str(p)))


def stapler(action, target):
    # Both actions ask Apple's ticket service, which can lag behind the
    # accepted submission or drop one lookup (0.66.1: `validate` failed once
    # on a helper stapled seconds before). Bound retries; fail if it persists.
    for attempt in range(6):
        result = subprocess.run(['xcrun', 'stapler', action, str(target)], timeout=120)
        if result.returncode == 0:
            return
        if attempt == 5:
            result.check_returncode()
        time.sleep(20)


def staple(app):
    for helper in nested_apps(app):
        stapler('staple', helper)
    verify(app)


def verify(app):
    for helper in nested_apps(app):
        stapler('validate', helper)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', '--all-architectures', str(app)], check=True, timeout=120)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--verify-only', action='store_true')
    args = parser.parse_args()
    (verify if args.verify_only else staple)(args.app.resolve())
