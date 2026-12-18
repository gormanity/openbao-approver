#!/usr/bin/python3
"""Run all local development checks, including AppKit. Never start live acceptance."""
import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
PYTHON = ['/usr/bin/python3', '-B']


def run(name, command, folder):
    log = folder / (name + '.log')
    start = time.monotonic()
    result = {'stage': name, 'log': log.name, 'passed': False}
    with log.open('w') as stream:
        try:
            proc = subprocess.Popen(command, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=stream,
                                    stderr=subprocess.STDOUT, start_new_session=True)
            try:
                result['exit_code'] = proc.wait(timeout=780 if name == 'openbao' else 300)
                result['passed'] = proc.returncode == 0
            except (subprocess.TimeoutExpired, KeyboardInterrupt) as exc:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
                if isinstance(exc, KeyboardInterrupt):
                    raise
                result['error'] = 'timeout'
        except OSError as exc:
            result['error'] = type(exc).__name__
    if result['passed'] and name in ('swift', 'python'):
        content = log.read_text(errors='replace')
        pattern = r'Executed (\d+) tests?' if name == 'swift' else r'Ran (\d+) tests?'
        counts = re.findall(pattern, content)
        result['tests'] = int(counts[-1]) if counts else 0
        if not result['tests'] or re.search(r'\bskipped=[1-9]|\b[1-9]\d* (?:tests? )?skipped\b', content):
            result.update(passed=False, error='missing or skipped tests')
    result['seconds'] = round(time.monotonic() - start, 2)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--acceptance', action='store_true',
                        help='Also verify keyboard accessibility and disposable OpenBao')
    args = parser.parse_args()
    parent = ROOT / 'artifacts/validation'
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix=time.strftime('%Y%m%d-%H%M%S-'), dir=parent))
    print(folder, flush=True)
    stages = {
        'swift': ['./scripts/test.sh', 'swift'],
        'python': ['./scripts/test.sh', 'python'],
        'workflow': PYTHON + ['Tests/Integration/workflow.py'],
        'popup': PYTHON + ['Tests/Integration/popup-stability.py', '--output', folder / 'popup'],
        'routing': PYTHON + ['Tests/Integration/launch-settings.py', '--output', folder / 'routing'],
        'launch': PYTHON + ['Tests/Integration/launch-settings.py', '--full-launch', '--output', folder / 'launch'],
    }
    development_count = len(stages)
    if args.acceptance:
        stages['accessibility'] = PYTHON + ['Tests/Integration/launch-settings.py', '--accessibility', '--output', folder / 'accessibility']
        stages['openbao'] = PYTHON + ['Tests/Integration/acceptance.py']
    results = []
    for name, command in stages.items():
        result = run(name, command, folder)
        results.append(result)
        print('PASS' if result['passed'] else 'FAIL', name, result.get('tests', ''), flush=True)
        complete = len(results) == len(stages)
        summary = {
            'development_passed': len(results) >= development_count and
                                  all(r['passed'] for r in results[:development_count]),
            'automated_acceptance_passed': (complete and all(r['passed'] for r in results))
                                           if args.acceptance else None,
            'live_acceptance': 'not run',
            'owner_checks_outstanding': ['private prompt interaction', 'actual locked session',
                                         'signed live workflow with owner approval'],
            'stages': results,
        }
        (folder / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    return 0 if all(r['passed'] for r in results) else 1


if __name__ == '__main__':
    raise SystemExit(main())
