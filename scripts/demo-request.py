#!/usr/bin/env python3
"""Send synthetic request context and require demo-mode queue acknowledgment."""
import importlib.util
import pathlib
import uuid

root = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('bridge', root / 'integration/openbao_approver_bridge.py')
bridge = importlib.util.module_from_spec(spec); spec.loader.exec_module(bridge)
context = bridge.request_context(
    'Verify the approval workflow with a synthetic credential', 'password',
    '/usr/bin/python3 scripts/demo-run.py (synthetic child check)', str(root), credential_path='kv/data/approval/operator/example-service')
try:
    packet = bridge.handoff(str(uuid.uuid4()), root / 'build/OpenBao Approver.app', context=context, mode='demo')
    print('Running demo acknowledged synthetic request ' + packet['accessor'] + '. No approval or credential release occurred.')
except (RuntimeError, OSError) as error:
    raise SystemExit(str(error) if isinstance(error, RuntimeError) else 'Synthetic delivery failed; check private directory permissions.')
