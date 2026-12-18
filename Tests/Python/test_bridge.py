import uuid
import importlib.util, json, os, pathlib, tempfile, unittest
from unittest.mock import patch, MagicMock
ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('bridge', ROOT / 'integration/openbao_approver_bridge.py')
b = importlib.util.module_from_spec(spec); spec.loader.exec_module(b)
KEY = str(uuid.uuid4())
class BridgeTests(unittest.TestCase):
    def deliver(self, reply=lambda p: dict(version=1, accessor=p['accessor'], nonce=p['nonce'], mode=p['mode'], status='received'), launch_code=0):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        root = pathlib.Path(self.tmp.name)
        self.app = root / 'Approver.app'; self.app.mkdir()
        self.directory = root / 'demo-requests'
        self.context = b.request_context('Synthetic check', 'password', '/usr/bin/false (arguments hidden)', str(root))
        def wake(*args, **kwargs):
            self.packet_file = next(self.directory.glob('*.request'))
            self.packet = json.loads(self.packet_file.read_bytes())
            receipt = reply(self.packet)
            if receipt is not None:
                path = self.directory / (self.packet['nonce'] + '.receipt')
                path.write_text(json.dumps(receipt)); path.chmod(0o600)
            return MagicMock(returncode=launch_code)
        return patch.object(b.subprocess, 'run', side_effect=wake)
    def testBoundedContextAndModeAcknowledgedWithoutLaunchArguments(self):
        with self.deliver() as run:
            packet = b.handoff(KEY, self.app, context=self.context, mode='demo', timeout=0.1)
            self.assertEqual(packet['context'], self.context)
            self.assertEqual(run.call_args.args[0], ['/usr/bin/open', '-a', str(self.app)])
            self.assertEqual(list(self.directory.iterdir()), [])
    def testRunningAppAcknowledgmentSurvivesLaunchServicesFailure(self):
        with self.deliver(launch_code=1):
            self.assertEqual(b.handoff(KEY, self.app, context=self.context, mode='demo')['accessor'], KEY)
    def testMissingWrongModeAndForgedReceiptsFailClosedAndCleanUp(self):
        for reply in [lambda p: None,
                      lambda p: dict(version=1, accessor=p['accessor'], nonce=p['nonce'], mode='live', status='received'),
                      lambda p: dict(version=1, accessor=p['accessor'], nonce=KEY, mode='demo', status='received'),
                      lambda p: dict(version=1, accessor=p['accessor'], nonce=p['nonce'], mode='demo', status='approved')]:
            with self.subTest(reply=reply), self.deliver(reply):
                with self.assertRaises(RuntimeError): b.handoff(KEY, self.app, context=self.context, mode='demo', timeout=0.01)
                self.assertEqual(list(self.directory.iterdir()), [])
    def testUnsafeRequestDirectoriesAreRejected(self):
        with tempfile.TemporaryDirectory() as root:
            app = pathlib.Path(root) / 'Approver.app'; app.mkdir()
            directory = pathlib.Path(root) / 'demo-requests'; directory.symlink_to(root)
            context = b.request_context('Synthetic', 'password', 'false', root)
            with self.assertRaises(RuntimeError): b.handoff(KEY, app, context=context, mode='demo')
    def testContextRejectsControlsOversizeAndUnknownClaims(self):
        good = b.request_context('Synthetic', 'password', 'false', '/tmp')
        for key, value in [('reason', 'Fake\nApprove'), ('command', '\x1b[2J'), ('reason', '\u202eFake'), ('reason', 'x' * 241), ('directory', 'relative')]:
            with self.subTest(key=key, value=value), self.assertRaises(RuntimeError):
                b.validate_context(dict(good, **{key: value}))
        with self.assertRaises(RuntimeError): b.validate_context(dict(good, entityName='Owner'))
    def testOptionalCredentialReferenceIsBoundedAndRemainsDisplayContext(self):
        context = b.request_context('Synthetic', 'value', 'false', '/tmp',
                                    credential_path='kv/data/approval/operator/test')
        self.assertEqual(context['credentialPath'], 'kv/data/approval/operator/test')
        for path in [None, '', 'https://evil.test', 'kv/data/approval/../owner/test',
                     'kv/data/approval/operator/test\nApprove', 'kv/data/approval/\u202eFake',
                     'kv/data/approval/' + 'x' * 256]:
            with self.subTest(path=path), self.assertRaises(RuntimeError):
                b.validate_context(dict(context, credentialPath=path))
        with self.deliver():
            packet = b.handoff(KEY, self.app, context=context, mode='demo')
            self.assertEqual(packet['context'], context)
    def testReceiptAndUnsafeSymlink(self):
        with tempfile.TemporaryDirectory() as root:
            parent = pathlib.Path(root) / 'app'; parent.mkdir(mode=0o700)
            directory = parent / 'cancelled'; directory.mkdir(mode=0o700)
            self.assertFalse(b.cancelled(KEY, directory))
            receipt = directory / KEY; receipt.write_text('denied\n'); receipt.chmod(0o600)
            self.assertTrue(b.cancelled(KEY, directory))
            receipt.unlink(); receipt.symlink_to('/dev/null')
            with self.assertRaises(OSError): b.cancelled(KEY, directory)
    def testPermissionsFailClosed(self):
        with tempfile.TemporaryDirectory() as root:
            parent = pathlib.Path(root) / 'app'; parent.mkdir(mode=0o700)
            directory = parent / 'cancelled'; directory.mkdir(mode=0o755); directory.chmod(0o755)
            with self.assertRaises(RuntimeError): b.cancelled(KEY, directory)
    def testOpaqueAccessorPreservesCaseAcrossDeliveryAndCancellation(self):
        key = 'AbCdEfGhIjKlMnOpQrStUvWx'
        self.assertEqual(b.validate(key), key)
        with self.deliver():
            packet = b.handoff(key, self.app, context=self.context, mode='demo')
            self.assertEqual(packet['accessor'], key)
        with tempfile.TemporaryDirectory() as root:
            parent = pathlib.Path(root) / 'app'; parent.mkdir(mode=0o700)
            directory = parent / 'cancelled'; directory.mkdir(mode=0o700)
            receipt = directory / b.receipt_name(key); receipt.write_text('denied\n'); receipt.chmod(0o600)
            self.assertTrue(b.cancelled(key, directory))
            self.assertFalse(b.cancelled(key.lower(), directory))
    def testInvalidAccessor(self):
        for key in ['../../x', 's.secret-token', '$(whoami)', KEY + '?endpoint=evil', 'a' * 23, 'a' * 25, 'a' * 23 + '/', 'a' * 23 + 'é']:
            with self.assertRaises(RuntimeError): b.validate(key)
