"""Owner signing selects an existing profile-bound key without exporting it."""
import datetime, hashlib, importlib.util, pathlib, plistlib, tempfile, unittest
from unittest.mock import MagicMock, patch

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('sign_local', ROOT / 'scripts/sign-local.py')
local = importlib.util.module_from_spec(spec); spec.loader.exec_module(local)
CERTIFICATE = b'SYNTHETIC_PUBLIC_CERTIFICATE'
DIGEST = hashlib.sha1(CERTIFICATE).hexdigest().upper()

class LocalSigningTests(unittest.TestCase):
    def profile(self):
        return {'ExpirationDate': datetime.datetime(2099, 1, 1), 'TeamIdentifier': ['ABCDE12345'],
                'Platform': ['OSX'], 'DeveloperCertificates': [CERTIFICATE],
                'Entitlements': {'com.apple.application-identifier': 'ABCDE12345.org.example.OpenBaoApprover',
                                 'com.apple.developer.team-identifier': 'ABCDE12345',
                                 'keychain-access-groups': ['ABCDE12345.*']}}
    def testExistingMatchingKeyInvokesBuildWithoutImportOrExport(self):
        with tempfile.TemporaryDirectory() as directory:
            profile = pathlib.Path(directory) / 'profile.provisionprofile'; profile.touch()
            calls = [MagicMock(stdout=plistlib.dumps(self.profile())),
                     MagicMock(stdout='  1) '+DIGEST+' "Developer ID Application: Synthetic"\n')]
            with patch.object(local.subprocess, 'run', side_effect=calls) as run, patch.object(local.os, 'execve') as execute, patch.object(local.os, 'chdir'), patch.dict(local.os.environ, {}, clear=True):
                local.main(profile)
                self.assertEqual([call.args[0][1] for call in run.call_args_list], ['cms', 'find-identity'])
                self.assertEqual(execute.call_args.args[0], '/bin/zsh')
                environment = execute.call_args.args[2]
                self.assertEqual(environment['DEVELOPER_ID_APPLICATION'], DIGEST)
                self.assertEqual(environment['EMBEDDED_PROFILE'], str(profile.resolve()))
    def testUnrelatedKeyNeverInvokesBuild(self):
        with tempfile.TemporaryDirectory() as directory:
            profile = pathlib.Path(directory) / 'profile.provisionprofile'; profile.touch()
            calls = [MagicMock(stdout=plistlib.dumps(self.profile())),
                     MagicMock(stdout='  1) '+'A'*40+' "Developer ID Application: Other"\n')]
            with patch.object(local.subprocess, 'run', side_effect=calls), patch.object(local.os, 'execve') as execute, patch.dict(local.os.environ, {}, clear=True):
                with self.assertRaises(ValueError): local.main(profile)
                execute.assert_not_called()
