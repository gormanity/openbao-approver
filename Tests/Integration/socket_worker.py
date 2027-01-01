"""Exercise the packaged HTTP client and transaction over the fixture's Unix socket."""
import http.client
import importlib.util
from pathlib import Path
import socket

root = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('worker', root / 'worker.py')
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class LocalConnection(http.client.HTTPConnection):
    def __init__(self, config):
        super().__init__('localhost', timeout=5)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5)
        self.sock.connect(str(root.parents[2] / 'api.sock'))

    def request(self, method, url, *args, **kwargs):
        if url.startswith('/v1/openbao-approver/'):
            url_for_trace = url.replace('/v1/openbao-approver/', '/v1/', 1)
        else:
            url_for_trace = url
        operation = {'/v1/auth/userpass/login/metadata-reader': 'inspect', '/v1/auth/userpass/login/fixture': 'login', '/v1/sys/control-group/request': 'review',
                     '/v1/sys/control-group/authorize': 'authorize', '/v1/auth/token/revoke-self': 'revoke'}[url_for_trace]
        with (root / 'trace').open('a') as stream:
            print(operation, file=stream)
        super().request(method, url, *args, **kwargs)


worker.Connection = LocalConnection
worker.main()
