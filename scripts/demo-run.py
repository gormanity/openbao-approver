#!/usr/bin/env python3
"""Human-operated end-to-end demo: local decision, synthetic value, fixed child.

Never use this local decision protocol for real credentials. Live helpers must
unwrap through OpenBao; local receipts cannot authorize release.
"""
import importlib.util
import os
import pathlib
import subprocess
import sys
import time
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('bridge', ROOT / 'integration/openbao_approver_bridge.py')
bridge = importlib.util.module_from_spec(spec); spec.loader.exec_module(bridge)
CHILD = 'import os; assert os.environ.get("SYNTHETIC_SECRET") == "synthetic-demo-value"; print("Synthetic child received its field. No credential value was printed.")'

def main():
    context = bridge.request_context('Check synthetic field injection into a child process', 'password',
                                    '/usr/bin/python3 (fixed synthetic field check)', str(ROOT), credential_path='kv/data/approval/operator/example-service')
    packet = bridge.handoff(str(uuid.uuid4()), ROOT / 'build/OpenBao Approver.app', context=context, mode='demo')
    print('Demo received the request. Use Approve or Deny in the app; approval asks for macOS authentication.', flush=True)
    folder = bridge.private_directory(ROOT / 'build/demo-requests')
    name = packet['nonce'] + '.decision'
    try:
        cutoff = time.monotonic() + 300
        while time.monotonic() < cutoff:
            decision = bridge.read_receipt(folder, name)
            if decision is not None:
                expected = dict(version=1, accessor=packet['accessor'], nonce=packet['nonce'], mode='demo', status='approved')
                if decision != expected:
                    print('Synthetic request denied, expired or unavailable. No child started.')
                    return 1
                env = {'PATH': '/usr/bin:/bin', 'SYNTHETIC_SECRET': 'synthetic-demo-value'}
                return subprocess.run(['/usr/bin/python3', '-I', '-c', CHILD], cwd=ROOT, env=env).returncode
            time.sleep(0.1)
        print('Synthetic approval timed out. No child started.')
        return 1
    finally:
        try: os.unlink(name, dir_fd=folder)
        except FileNotFoundError: pass
        os.close(folder)

if __name__ == '__main__':
    try: sys.exit(main())
    except (RuntimeError, OSError): sys.exit('Synthetic workflow unavailable. No child started.')
