"""End-to-end acceptance on a fresh Unix-only server and private fixture inbox."""
import importlib.util
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
from types import SimpleNamespace

from disposable_bao import disposable, ROOT, PATH, Rejected

HERE = Path(__file__).resolve().parent
REVIEW = ['login', 'review', 'revoke']
TRACES = {'deny': [], 'expiry': [], 'cancel-review': [], 'locked': [], 'wrong-group': [],
          'auto-approve': ['inspect', 'review', 'revoke', 'login', 'review', 'authorize', 'revoke'],
          'auto-cancel': ['inspect', 'review', 'revoke'],
          'single-cancel': REVIEW, 'single-approve': REVIEW + ['login', 'review', 'authorize', 'revoke'],
          'cancel-approve': REVIEW, 'approve': REVIEW + ['login', 'review', 'authorize', 'revoke']}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def build(folder):
    app = folder / 'Acceptance.app'
    exe = app / 'Contents/MacOS/Acceptance'
    resources = app / 'Contents/Resources'
    exe.parent.mkdir(parents=True)
    resources.mkdir()
    shutil.copyfile(ROOT / 'Resources/transport.py', resources / 'worker.py')
    shutil.copyfile(HERE / 'socket_worker.py', resources / 'transport.py')
    (resources / 'endpoint.json').write_text('{"username":"fixture"}')
    sources = list((ROOT / 'Sources/ApproverCore').glob('*.swift'))
    # Restrict all substitutions to a temporary compilation unit. Refuse source drift.
    changes = {
        'Store.swift': {}, 'Transport.swift': {},
        'Receipts.swift': {'FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OpenBao Approver/cancelled", isDirectory: true)':
                           'Fixture.root.appendingPathComponent("cancelled", isDirectory: true)'},
        'Keychain.swift': {'guard let group else { throw PrivateError.signing }': 'let group = "test-only"',
                           'SecItemCopyMatching(query as CFDictionary, &data)': 'Fixture.lookupReader(query as CFDictionary, &data)',
                           'SecItemCopyMatching(query as CFDictionary, &result)': 'Fixture.lookup(query as CFDictionary, &result)',
                           'SecItemCopyMatching(query as CFDictionary, nil)': 'errSecInteractionNotAllowed'},
    }
    for name, replacements in changes.items():
        text = (ROOT / 'Sources/OpenBaoApprover' / name).read_text().replace('import ApproverCore\n', '')
        for original, replacement in replacements.items():
            require(text.count(original) == 1, 'Review fixture isolation for ' + name)
            text = text.replace(original, replacement)
        target = folder / name
        target.write_text(text)
        sources.append(target)
    subprocess.run(['/usr/bin/swiftc', '-swift-version', '5', '-parse-as-library',
                    '-target', platform.machine() + '-apple-macosx13.0',
                    '-module-cache-path', ROOT / '.build/workflow-cache',
                    *sources, HERE / 'acceptance.swift', '-o', exe], check=True)
    return app, exe, resources / 'trace'


def exercise(server, bundle, scenario, namespace=""):
    success = scenario in ("approve", "single-approve", "auto-approve")
    prefix = namespace + "/" if namespace else ""
    relative = PATH.replace("kv/", "secrets/", 1) if namespace else PATH
    app, exe, trace = bundle
    trace.write_text('')
    bridge = load(ROOT / 'integration/openbao_approver_bridge.py')
    bridge.DIRECTORY = server.folder / 'cancelled'
    cancelled = bridge.cancelled
    bridge.cancelled = lambda key: cancelled(key, bridge.DIRECTORY)
    child = "import os,sys; sys.exit(os.environ.get('OPENBAO_NATIVE_TEST') != 'synthetic-approval-operator')"
    state = {'started': False, 'received': False, 'blocked': False, 'released': False}

    def wake(args, **kwargs):
        require(args == ['/usr/bin/open', '-a', str(app), '--args', '--live'], 'Unexpected wake target')
        result = subprocess.run([exe, scenario, namespace], cwd=server.folder, input=json.dumps([server.password, server.reader]).encode(),
                                stdout=subprocess.PIPE, timeout=20, check=True)
        require(result.stdout.strip() == b'complete', 'Missing Store completion')

    bridge.subprocess = SimpleNamespace(run=wake, DEVNULL=subprocess.DEVNULL, TimeoutExpired=subprocess.TimeoutExpired)
    deliver = bridge.handoff

    def handoff(key, target, **kwargs):
        require(key == state['wrap']['accessor'] and target == app, 'Unexpected request')
        packet = deliver(key, target, **kwargs)
        state['received'] = True
        return packet

    bridge.handoff = handoff

    def api(path, data=None, token=None):
        if path == prefix + 'sys/wrapping/unwrap':
            require(state['received'] and token == state['wrap']['token'], 'Unacknowledged unwrap')
        try:
            response = server.api(path, data, token)
        except Rejected as error:
            if path == prefix + 'sys/wrapping/unwrap' and error.status in (400, 403):
                state['blocked'] = True
            raise
        if path == prefix + relative:
            require('wrap_info' in response and response['wrap_info'], 'Missing gate')
            state['wrap'] = response['wrap_info']
        if path == prefix + 'sys/wrapping/unwrap':
            state['released'] = True
        return response

    def run(args, *, env):
        state['started'] = True
        require(success and state['released'] and args == command, 'Unexpected child')
        return subprocess.run(args, env={'PATH': '/usr/bin:/bin', 'OPENBAO_NATIVE_TEST': env['OPENBAO_NATIVE_TEST']},
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=True)

    # Exercise only the disposable server and fixed synthetic child.
    command = ['/usr/bin/python3', '-I', '-c', child]
    config = json.loads(server.config.read_text())
    token = api(prefix + 'auth/approle/login', config)['auth']['client_token']
    try:
        wrap = api(prefix + relative, token=token)['wrap_info']
        context = bridge.request_context('Isolated acceptance', 'value', 'Synthetic check',
                                         str(server.folder), credential_path=prefix + relative)
        handoff(wrap['accessor'], app, context=context)
        if not bridge.cancelled(wrap['accessor']):
            try:
                reply = api(prefix + 'sys/wrapping/unwrap', {}, wrap['token'])
            except Rejected:
                require(not success and state['blocked'], 'Unexpected unwrap failure')
            else:
                require(not bridge.cancelled(wrap['accessor']), 'Cancelled before launch')
                run(command, env={'OPENBAO_NATIVE_TEST': reply['data']['data']['value']})
    finally:
        api(prefix + 'auth/token/revoke-self', {}, token)
    require(state['received'] and trace.read_text().splitlines() == TRACES[scenario], 'Unexpected API sequence')
    require(state['started'] == state['released'] == success, 'Unexpected release or child state')
    if success:
        try:
            server.api(prefix + 'sys/wrapping/unwrap', {}, state['wrap']['token'])
        except Rejected as error:
            require(error.status in (400, 403), 'Unexpected replay response')
        else:
            raise RuntimeError('Second unwrap succeeded')
    else:
        require(state['blocked'] or scenario == 'deny', 'No blocked unwrap observed')
        auth = server.api(prefix + 'auth/userpass/login/fixture', {'password': server.password})['auth']['client_token']
        try:
            data = server.api(prefix + 'sys/control-group/request', {'accessor': state['wrap']['accessor']}, auth)['data']
            require(data['approved'] is False and data['request_path'] == relative, 'Server decision mismatch')
        finally:
            server.api(prefix + 'auth/token/revoke-self', {}, auth)
    print('PASS', scenario, flush=True)


def main():
    os.umask(0o077)
    with disposable() as server:
        print('PASS isolated OpenBao, separate identities, reviewer KV denied', flush=True)
        bundle = build(server.folder)
        for scenario in TRACES:
            exercise(server, bundle, scenario)


if __name__ == '__main__':
    main()
