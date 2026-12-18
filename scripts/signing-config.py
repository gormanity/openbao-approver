#!/usr/bin/env python3
"""Validate nonsecret signing metadata; never import or export private keys."""
import datetime
import fnmatch
import hashlib
import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys

BUNDLE_ID = os.environ.get('APPROVER_BUNDLE_ID', 'org.example.OpenBaoApprover')


def entitlements(profile, certificate_sha1, expected_team=None, now=None):
    now = now or datetime.datetime.now(datetime.timezone.utc)
    expires = profile.get('ExpirationDate')
    if not isinstance(expires, datetime.datetime):
        raise ValueError('Profile has no expiration date')
    if expires.tzinfo is None:
        expires = expires.replace(tzinfo=datetime.timezone.utc)
    if expires <= now:
        raise ValueError('Provisioning profile has expired')
    teams = profile.get('TeamIdentifier', [])
    if len(teams) != 1 or not re.fullmatch(r'[A-Z0-9]{10}', teams[0]):
        raise ValueError('Profile must identify one valid signing team')
    team = teams[0]
    if expected_team and team != expected_team:
        raise ValueError('TEAM_ID does not match the profile')
    if 'OSX' not in profile.get('Platform', []):
        raise ValueError('A macOS provisioning profile is required')
    allowed = profile.get('Entitlements', {})
    if allowed.get('com.apple.developer.team-identifier') != team:
        raise ValueError('Profile entitlement team does not match')
    if allowed.get('get-task-allow') or allowed.get('com.apple.security.get-task-allow'):
        raise ValueError('Use a distribution profile without debug task access')
    app_id = team + '.' + BUNDLE_ID
    pattern = allowed.get('com.apple.application-identifier', '')
    if not isinstance(pattern, str) or not pattern or not fnmatch.fnmatchcase(app_id, pattern):
        raise ValueError('Profile does not authorize the Approver application identifier')
    groups = allowed.get('keychain-access-groups', [])
    if not isinstance(groups, list) or not any(isinstance(group, str) and fnmatch.fnmatchcase(app_id, group) for group in groups):
        raise ValueError('Profile does not authorize the Approver Keychain access group')
    certificates = profile.get('DeveloperCertificates', [])
    if not any(isinstance(cert, bytes) and hashlib.sha1(cert).hexdigest().upper() == certificate_sha1.upper() for cert in certificates):
        raise ValueError('Selected signing certificate is not included in the profile')
    return {'com.apple.application-identifier': app_id,
            'com.apple.developer.team-identifier': team,
            'keychain-access-groups': [app_id]}


def prepare(environment, output):
    explicit = environment.get('SIGN_IDENTITY')
    developer_id = environment.get('DEVELOPER_ID_APPLICATION')
    if explicit and developer_id and explicit != developer_id:
        raise ValueError('SIGN_IDENTITY and DEVELOPER_ID_APPLICATION disagree')
    identity = explicit or developer_id
    if not identity:
        if environment.get('EMBEDDED_PROFILE') or environment.get('TEAM_ID'):
            raise ValueError('Signing options require SIGN_IDENTITY or DEVELOPER_ID_APPLICATION')
        return {'mode': 'demo', 'identity': None}
    if identity == '-':
        raise ValueError('For ad hoc demo builds, omit signing variables')
    profile_path = environment.get('EMBEDDED_PROFILE')
    if not profile_path:
        raise ValueError('EMBEDDED_PROFILE is required for the protected Keychain access group')
    identities = subprocess.run(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'],
                                check=True, capture_output=True, text=True).stdout
    matches = re.findall(r'\b([0-9A-Fa-f]{40})\s+"([^"]+)"', identities)
    selected = [(digest, name) for digest, name in matches if identity.upper() == digest.upper() or identity == name]
    if len(selected) != 1 or not selected[0][1].startswith('Developer ID Application:'):
        raise ValueError('Selected Developer ID Application identity is not available to this session')
    profile_file = pathlib.Path(profile_path).expanduser().resolve(strict=True)
    result = subprocess.run(['/usr/bin/security', 'cms', '-D', '-i', str(profile_file)],
                            check=True, capture_output=True)
    profile = plistlib.loads(result.stdout)
    values = entitlements(profile, selected[0][0], environment.get('TEAM_ID'))
    output.write_bytes(plistlib.dumps(values))
    return {'mode': 'signed', 'identity': selected[0][0],
            'team': values['com.apple.developer.team-identifier'], 'profile': str(profile_file)}


if __name__ == '__main__':
    try:
        print(json.dumps(prepare(os.environ, pathlib.Path(sys.argv[1]))))
    except (ValueError, OSError, KeyError, TypeError, IndexError, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        # CMS contents may include device IDs; do not echo raw command output/profile.
        message = str(error) if isinstance(error, ValueError) else 'Signing metadata could not be validated'
        sys.exit(message)
