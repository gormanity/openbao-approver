"""Profile preflight must reject the wrong app/team/certificate before signing."""
import copy, datetime, hashlib, importlib.util, pathlib, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('signing', ROOT / 'scripts/signing-config.py')
signing = importlib.util.module_from_spec(spec); spec.loader.exec_module(signing)
TEAM = 'ABCDE12345'
CERTIFICATE = b'SYNTHETIC_PUBLIC_CERTIFICATE'
DIGEST = hashlib.sha1(CERTIFICATE).hexdigest()

class SigningConfigTests(unittest.TestCase):
    def profile(self):
        return {'ExpirationDate': datetime.datetime(2099, 1, 1), 'TeamIdentifier': [TEAM],
                'Platform': ['OSX'], 'DeveloperCertificates': [CERTIFICATE],
                'Entitlements': {'com.apple.application-identifier': TEAM + '.' + signing.BUNDLE_ID,
                                 'com.apple.developer.team-identifier': TEAM,
                                 'keychain-access-groups': [TEAM + '.*']}}
    def testProfileNarrowsWildcardToAppSpecificGroup(self):
        result = signing.entitlements(self.profile(), DIGEST)
        self.assertEqual(result['keychain-access-groups'], [TEAM + '.' + signing.BUNDLE_ID])
        self.assertNotIn('com.apple.security.get-task-allow', result)
    def testWrongAppGroupTeamCertificatePlatformOrExpiryFails(self):
        changes = [('ExpirationDate', datetime.datetime(2000, 1, 1)),
                   ('Platform', ['iOS']), ('DeveloperCertificates', [b'OTHER_CERTIFICATE']),
                   ('TeamIdentifier', ['OTHER12345'])]
        for key, value in changes:
            profile = self.profile(); profile[key] = value
            with self.subTest(key=key), self.assertRaises(ValueError): signing.entitlements(profile, DIGEST)
        for key, value in [('com.apple.application-identifier', TEAM + '.some.other.app'),
                           ('keychain-access-groups', [TEAM + '.some.other.app']),
                           ('com.apple.developer.team-identifier', 'OTHER12345'),
                           ('get-task-allow', True), ('com.apple.security.get-task-allow', True)]:
            profile = self.profile(); profile['Entitlements'][key] = value
            with self.subTest(entitlement=key), self.assertRaises(ValueError): signing.entitlements(profile, DIGEST)
        with self.assertRaises(ValueError): signing.entitlements(self.profile(), DIGEST, 'OTHER12345')
    def testNoSilentFallbackWhenDeveloperIdentityLacksProfile(self):
        with tempfile.TemporaryDirectory() as root:
            output = pathlib.Path(root) / 'entitlements.plist'
            with self.assertRaisesRegex(ValueError, 'EMBEDDED_PROFILE'):
                signing.prepare({'DEVELOPER_ID_APPLICATION': 'Developer ID Application: Synthetic'}, output)
            self.assertFalse(output.exists())
    def testDemoHasNoSigningEntitlementsAndConflictingOptionsFail(self):
        with tempfile.TemporaryDirectory() as root:
            output = pathlib.Path(root) / 'entitlements.plist'
            self.assertEqual(signing.prepare({}, output), {'mode': 'demo', 'identity': None})
            self.assertFalse(output.exists())
            for environment in [{'SIGN_IDENTITY': '-'}, {'TEAM_ID': TEAM},
                                {'SIGN_IDENTITY': 'one', 'DEVELOPER_ID_APPLICATION': 'another'}]:
                with self.assertRaises(ValueError): signing.prepare(environment, output)
