#!/usr/bin/env python3
"""Owner-invoked local signing with an existing key and an Apple-issued profile.

No key export/import, credential arguments, profile upload or Keychain ACL change.
Run in the owner's normal terminal when the agent's Keychain view is restricted.
"""
import hashlib
import importlib.util
import os
import pathlib
import plistlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main(profile_path):
    profile_path = pathlib.Path(profile_path).expanduser().resolve(strict=True)
    decoded = subprocess.run(['/usr/bin/security', 'cms', '-D', '-i', str(profile_path)],
                             check=True, capture_output=True)
    profile = plistlib.loads(decoded.stdout)
    candidates = subprocess.run(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'],
                                check=True, capture_output=True, text=True).stdout
    certificates = {hashlib.sha1(cert).hexdigest().upper() for cert in profile.get('DeveloperCertificates', []) if isinstance(cert, bytes)}
    hint = os.environ.get('SIGN_IDENTITY') or os.environ.get('DEVELOPER_ID_APPLICATION')
    matches = [(digest, name) for digest, name in re.findall(r'\b([0-9A-Fa-f]{40})\s+"([^"]+)"', candidates)
               if name.startswith('Developer ID Application:') and digest.upper() in certificates
               and (not hint or hint == name or hint.upper() == digest.upper())]
    if len(matches) != 1:
        raise ValueError('Expected one available Developer ID Application key matching this profile. Check native Keychain access; set SIGN_IDENTITY to select among multiple matches.')
    spec = importlib.util.spec_from_file_location('signing_config', ROOT / 'scripts/signing-config.py')
    signing = importlib.util.module_from_spec(spec); spec.loader.exec_module(signing)
    signing.entitlements(profile, matches[0][0], os.environ.get('TEAM_ID'))
    environment = os.environ.copy()
    environment.pop('SIGN_IDENTITY', None)
    environment['DEVELOPER_ID_APPLICATION'] = matches[0][0]
    environment['EMBEDDED_PROFILE'] = str(profile_path)
    os.chdir(ROOT)
    os.execve('/bin/zsh', ['zsh', str(ROOT / 'scripts/build.sh')], environment)


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit('Usage: python3 scripts/sign-local.py /absolute/path/to/Approver.provisionprofile')
    try:
        main(sys.argv[1])
    except (ValueError, OSError, TypeError, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        sys.exit(str(error) if isinstance(error, ValueError) else 'Local signing preparation failed. No credential or raw profile output was logged.')
