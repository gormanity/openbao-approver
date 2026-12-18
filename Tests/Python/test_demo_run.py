"""Synthetic decisions cannot leak a vault session or accidentally start children."""
import contextlib, importlib.util, io, os, pathlib, tempfile, unittest
from unittest.mock import MagicMock, patch
ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('demo_run', ROOT / 'scripts/demo-run.py')
demo = importlib.util.module_from_spec(spec); spec.loader.exec_module(demo)

class DemoRunTests(unittest.TestCase):
    def runDecision(self, status):
        self.child = MagicMock(return_value=MagicMock(returncode=0))
        with tempfile.TemporaryDirectory() as directory:
            folder = os.open(directory, os.O_RDONLY)
            packet = dict(version=1, accessor='synthetic-accessor', nonce='synthetic-nonce', mode='demo')
            decision = dict(packet, status=status)
            with patch.object(demo.bridge, 'handoff', return_value=packet), patch.object(demo.bridge, 'private_directory', return_value=folder), patch.object(demo.bridge, 'read_receipt', return_value=decision), patch.object(demo.subprocess, 'run', self.child), patch.dict(os.environ, {'BW_SESSION': 'SYNTHETIC_VAULT_SESSION'}), contextlib.redirect_stdout(io.StringIO()):
                return demo.main()
    def testSyntheticSuccessPassesOnlyFakeFieldToFixedChild(self):
        self.assertEqual(self.runDecision('approved'), 0)
        env = self.child.call_args.kwargs['env']
        self.assertEqual(set(env), {'PATH', 'SYNTHETIC_SECRET'})
        self.assertEqual(env['SYNTHETIC_SECRET'], 'synthetic-demo-value')
        self.assertEqual(self.child.call_args.args[0][:2], ['/usr/bin/python3', '-I'])
    def testDenyAndExpiryNeverStartAChild(self):
        for status in ['denied', 'expired', 'received']:
            with self.subTest(status=status):
                self.assertEqual(self.runDecision(status), 1)
                self.child.assert_not_called()
