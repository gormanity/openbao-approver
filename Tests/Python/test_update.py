"""Exercise actual macOS exchange and rollback using only disposable directories."""
from pathlib import Path
import subprocess
import tempfile
import unittest


class UpdateTests(unittest.TestCase):
    def test_swap_and_restore(self):
        script = Path(__file__).resolve().parents[2] / 'scripts/swap-bundles.py'
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / 'Installed App.app'
            candidate = Path(directory) / 'Candidate.app'
            app.mkdir()
            candidate.mkdir()
            (app / 'obsolete').write_text('original')
            (candidate / 'current').write_text('replacement')
            command = ['/usr/bin/python3', '-B', script, app, candidate]
            subprocess.run(command, check=True)
            self.assertFalse((app / 'obsolete').exists())
            self.assertEqual((app / 'current').read_text(), 'replacement')
            subprocess.run(command, check=True)
            self.assertEqual((app / 'obsolete').read_text(), 'original')
            self.assertFalse((app / 'current').exists())
