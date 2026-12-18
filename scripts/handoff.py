#!/usr/bin/python3
"""Manual nonsecret handoff for demo or owner integration checks."""
import argparse, importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location('bridge', pathlib.Path(__file__).resolve().parents[1] / 'integration/openbao_approver_bridge.py')
bridge = importlib.util.module_from_spec(spec); spec.loader.exec_module(bridge)
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('accessor'); p.add_argument('--app', type=pathlib.Path, required=True)
p.add_argument('--demo', action='store_true', help='Require acknowledgment from synthetic demo mode')
p.add_argument('--reason', default='Review this request')
p.add_argument('--field', default='password')
p.add_argument('--credential-path', help='Unverified nonsecret KV API path, e.g. kv/data/approval/operator/test')
p.add_argument('--display-command', default='Manual delivery check (no command is executed)')
args = p.parse_args()
try:
    context = bridge.request_context(args.reason, args.field, args.display_command, str(pathlib.Path.cwd()), credential_path=args.credential_path)
    bridge.handoff(args.accessor, args.app, context=context, mode='demo' if args.demo else 'live')
    print('App acknowledged receipt. This is not approval.')
except (RuntimeError, OSError) as error:
    sys.exit(str(error) if isinstance(error, RuntimeError) else 'Local handoff failed. Check app path and private directory permissions.')
