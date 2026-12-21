"""Compile YabCore's actual extension action lease with AddressSanitizer in a temporary directory on macOS."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ExtensionActionLeaseTests(unittest.TestCase):
    def test_lease_outlives_the_callers_key(self):
        # 0.61.0 kept the caller's key by reference in the release timer: the
        # helper crashed 31 s after an action read, reloading every Chromium tab.
        source = (ROOT / 'YabCore/src/ext_actions.inc').read_text()
        start = source.index('static std::map<std::string, double> extensionActionLeases;')
        end = source.index('static void ExtensionActionCollect(', start)
        with tempfile.TemporaryDirectory(dir=os.environ.get('YAB_FARM_OUT')) as directory:
            out = Path(directory)
            (out / 'lease.inc').write_text(source[start:end])
            binary = out / 'extension-action-lease'
            subprocess.run(['clang++', '-std=c++20', '-fobjc-arc', '-fsanitize=address', '-g',
                            '-framework', 'Foundation', '-I', str(out),
                            str(ROOT / 'YabCore/tests/extension_action_lease_test.mm'), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == '__main__':
    unittest.main()
