#!/usr/bin/env python3
"""Inspect the Git index or an explicit tree. Never echo matching content."""
import ipaddress
from pathlib import Path
import re
import subprocess
import sys
import tempfile

RULES = {
    'home path': r'/(?:Users|home)/[^/\s]+/|[~]/Code/',
    'email': r'[\w.+-]+@[\w.-]+\.[a-z]{2,}',
    'local host': r'\b[\w.-]+\.(?:lan|internal|local|home\.arpa)\b(?!\.(?:json|xcconfig))',
    'team identifier': r'\b[A-Z0-9]{10}\b(?=.*(?:TEAM_ID|subject\.OU))|(?:TEAM_ID|subject\.OU).*\b[A-Z0-9]{10}\b',
}
IP = re.compile(r'(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?![\w.])|(?<!\w)f[cd][a-f0-9]{2}:[a-f0-9:]+', re.I)
EXAMPLES = [ipaddress.ip_network(s) for s in ('192.0.2.0/24', '198.51.100.0/24', '203.0.113.0/24')]


def findings(line, private):
    for name, pattern in RULES.items():
        if re.search(pattern, line, 0 if name == 'team identifier' else re.I):
            yield name
    if any(value in line.casefold() for value in private):
        yield 'local identifier'
    for match in IP.finditer(line):
        try:
            address = ipaddress.ip_address(match.group())
        except ValueError:
            continue
        if not address.is_loopback and not any(address in net for net in EXAMPLES):
            yield 'IP address'


def main():
    git = lambda *args: subprocess.check_output(['git', *args])
    tree = sys.argv[1] if len(sys.argv) > 1 else git('write-tree').decode().strip()
    rules = Path(git('rev-parse', '--git-path', 'private-terms').decode().strip())
    private = [v.strip().casefold() for v in rules.read_text().splitlines() if v.strip()] if rules.exists() else []
    failed = False
    with tempfile.TemporaryDirectory() as tmp:
        for entry in git('ls-tree', '-rz', tree).split(b'\0'):
            if not entry:
                continue
            meta, raw = entry.split(b'\t', 1)
            mode, kind, oid = meta.split()
            name = raw.decode()
            if mode not in (b'100644', b'100755') or Path(name).suffix in {'.p12', '.pem', '.key', '.provisionprofile'}:
                sys.exit('Unexpected file type in public tree')
            data = git('cat-file', 'blob', oid)
            path = Path(tmp) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            for n, line in enumerate([name] + data.decode(errors='ignore').splitlines()):
                for reason in findings(line, private):
                    print(f'{name}:{n} {reason}', file=sys.stderr)
                    failed = True
        subprocess.run(['gitleaks', 'dir', '--redact=100', '--no-banner', tmp], check=True)
    if failed:
        sys.exit('Public source check failed')


if __name__ == '__main__':
    main()
