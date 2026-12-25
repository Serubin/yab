"""Compile YabCore's actual popup lease and its window-closed fallback on macOS."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PopupWindowClosedTests(unittest.TestCase):
    def test_a_popup_whose_window_goes_silently_is_told_closed_once(self):
        # An extension unloaded under its popup: Chrome drops the popup's host
        # before its window, its closed hook never ran, and Yab's popover
        # stayed up, white, for a popup that was gone.
        source = (ROOT / 'YabCore/src/owncef_native.inc').read_text()
        start = source.index('struct NativePopupLease {')
        end = source.index('static void NativeExtensionOwnerClosed(', start)
        with tempfile.TemporaryDirectory(dir=os.environ.get('YAB_FARM_OUT')) as directory:
            out = Path(directory)
            (out / 'popup_lease.inc').write_text(source[start:end])
            binary = out / 'popup-window-closed'
            subprocess.run(['clang++', '-std=c++20', '-fobjc-arc', '-fsanitize=address', '-g',
                            '-DCEF_YAB_OPTIONS_CREATION_VERSION=1', '-framework', 'Foundation', '-I', str(out),
                            str(ROOT / 'YabCore/tests/popup_window_closed_test.mm'), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == '__main__':
    unittest.main()
