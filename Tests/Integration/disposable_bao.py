"""Private, process-local OpenBao fixture. No CLI login, TCP listener or lab configuration."""
from contextlib import contextmanager
import hashlib
import http.client
import json
from pathlib import Path
import platform
import secrets
import shutil
import socket
import subprocess
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
VERSION = '2.7.3'
DIGESTS = {
    'arm64': '1189f85499b36c0134e8e6bf0bffe71dfe1b085ab5d223324a5bccc2a59d62f7',
    'x86_64': 'fff61d45dd5ca7bbae8668fc07e9d6c7a6662e94e5cdf729b798a8cfcb3a8196',
}
PATH = 'kv/data/approval/operator/test'
POLICY = '''path "kv/data/approval/operator/test" {
  capabilities = ["read"]
  control_group = {
    ttl = "5m"
    factor "fixture" {
      controlled_capabilities = ["read"]
      identity { group_names = ["testers"] approvals = 1 self_authorization = false }
    }
  }
}'''


def binary(folder):
    machine = platform.machine()
    arch = {'arm64': 'arm64', 'x86_64': 'amd64'}[machine]
    name = f'openbao_{VERSION}_darwin_{arch}.tar.gz'
    cache = ROOT / '.build/acceptance' / name
    cache.parent.mkdir(parents=True, exist_ok=True)
    if not cache.exists():
        url = f'https://github.com/openbao/openbao/releases/download/v{VERSION}/{name}'
        with tempfile.NamedTemporaryFile(dir=cache.parent) as download:
            subprocess.run(['/usr/bin/curl', '-q', '-fsSL', '--proto', '=https', '--max-time', '600',
                            '--output', download.name, url], check=True)
            if hashlib.sha256(download.read()).hexdigest() != DIGESTS[machine]:
                raise RuntimeError('OpenBao archive digest mismatch')
            shutil.copyfile(download.name, cache)
    target = folder / 'bao'
    with cache.open('rb') as stream:
        if hashlib.sha256(stream.read()).hexdigest() != DIGESTS[machine]:
            raise RuntimeError('Invalid cached OpenBao archive. Remove ' + str(cache))
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode='r:gz') as archive:
            member, = [m for m in archive if m.isfile() and Path(m.name).name == 'bao']
            with target.open('xb') as output:
                shutil.copyfileobj(archive.extractfile(member), output)
    target.chmod(0o700)
    return target


class Rejected(RuntimeError):
    def __init__(self, path, status):
        super().__init__(f'{path}: HTTP {status}')
        self.status = status


class Server:
    def __init__(self, folder):
        self.folder = folder
        self.sock = str(folder / 'api.sock')

    def api(self, path, data=None, token=None):
        conn = http.client.HTTPConnection('localhost', timeout=8)
        conn.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.sock.settimeout(8)
        conn.auto_open = False
        try:
            conn.sock.connect(self.sock)
            headers = {'Content-Type': 'application/json'}
            if token:
                headers['X-Vault-Token'] = token
            conn.request('GET' if data is None else 'POST', '/v1/' + path,
                         None if data is None else json.dumps(data), headers)
            response = conn.getresponse()
            raw = response.read()
            if response.status >= 300:
                raise Rejected(path, response.status)
            return json.loads(raw) if raw else {}
        finally:
            conn.close()

    def configure(self):
        init = self.api('sys/init', {'secret_shares': 1, 'secret_threshold': 1})
        if self.api('sys/unseal', {'key': init['keys'][0]})['sealed']:
            raise RuntimeError('Fixture is sealed')
        root = init['root_token']

        def put(path, data):
            return self.api(path, data, root)

        put('sys/mounts/kv', {'type': 'kv', 'options': {'version': '2'}})
        put('sys/auth/approle', {'type': 'approle'})
        put('sys/auth/userpass', {'type': 'userpass'})
        put('sys/policies/acl/reviewer', {'policy': (ROOT / 'integration/approver-policy.hcl').read_text()})
        put('sys/policies/acl/metadata-reader', {'policy': (ROOT / 'integration/metadata-policy.hcl').read_text()})
        self.reader = secrets.token_urlsafe(36)
        put('auth/userpass/users/metadata-reader', {'password': self.reader, 'token_policies': ['metadata-reader'],
                                                  'token_no_default_policy': True, 'token_ttl': 60})
        self.password = secrets.token_urlsafe(32)
        put('auth/userpass/users/fixture', {'password': self.password, 'token_policies': ['reviewer'],
                                            'token_no_default_policy': True, 'token_ttl': 120})
        auth = self.api('auth/userpass/login/fixture', {'password': self.password})['auth']
        put('identity/group', {'name': 'testers', 'type': 'internal', 'member_entity_ids': [auth['entity_id']]})
        put('sys/policies/acl/requester', {'policy': POLICY})
        put('auth/approle/role/requester', {'token_policies': ['requester']})
        self.config = self.folder / 'requester.json'
        self.config.write_text(json.dumps({
            'role_id': self.api('auth/approle/role/requester/role-id', token=root)['data']['role_id'],
            'secret_id': put('auth/approle/role/requester/secret-id', {})['data']['secret_id']}))
        self.config.chmod(0o600)
        put(PATH, {'data': {'value': 'synthetic-approval-operator'}})
        put('auth/token/revoke-self', {})
        try:
            self.api(PATH, token=auth['client_token'])
        except Rejected as error:
            if error.status != 403:
                raise
        else:
            raise RuntimeError('Approver could read KV')
        self.api('auth/token/revoke-self', {}, auth['client_token'])
        requester = self.api('auth/approle/login', json.loads(self.config.read_text()))['auth']['client_token']
        try:
            caps = self.api('sys/capabilities-self', {'paths': ['sys/control-group/authorize']}, requester)
            if caps['data']['sys/control-group/authorize'] != ['deny']:
                raise RuntimeError('Requester has authorization permissions')
        finally:
            self.api('auth/token/revoke-self', {}, requester)


@contextmanager
def disposable():
    # Short path for Darwin's sockaddr_un. mkdtemp creates an owner-only directory.
    with tempfile.TemporaryDirectory(dir='/tmp', prefix='approver-') as temp:
        folder = Path(temp)
        server = Server(folder)
        config = folder / 'fixture.hcl'
        config.write_text('''disable_mlock = true
disable_clustering = true
api_addr = "http://127.0.0.1:1"
storage "inmem" {}
listener "unix" {
  address = "''' + server.sock + '''"
  socket_mode = "0600"
  tls_disable = true
}
''')
        with subprocess.Popen([binary(folder), 'server', '-config=' + str(config)], cwd=folder,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              env={'HOME': temp, 'PATH': '/usr/bin:/bin', 'TMPDIR': temp}) as process:
            try:
                for _ in range(120):
                    if process.poll() is not None:
                        raise RuntimeError('Disposable server failed to start')
                    if Path(server.sock).is_socket():
                        break
                    time.sleep(.1)
                else:
                    raise TimeoutError('Disposable socket unavailable')
                server.configure()
                yield server
            finally:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
