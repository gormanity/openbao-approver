"""Pipe worker for the temporary Swift fixture. Only record operation names."""
import importlib.util
from pathlib import Path

root = Path(__file__).parent
spec = importlib.util.spec_from_file_location('worker', root / 'worker.py')
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class FixtureClient:
    def __init__(self, config):
        self.scenario = (root / 'scenario').read_text()

    def api(self, path, body, token=None):
        operations = {'auth/userpass/login/metadata-reader': 'inspect', 'auth/userpass/login/fixture': 'login', 'sys/control-group/request': 'review',
                      'sys/control-group/authorize': 'authorize', 'auth/token/revoke-self': 'revoke'}
        with (root / 'calls').open('a') as log:
            print(operations.get(path, 'unexpected'), file=log)
        if path == 'auth/userpass/login/metadata-reader' and body == {'password': 'reader'}:
            return {'auth': {'client_token': 'reader'}}
        if token == 'reader' and path in ('sys/control-group/request', 'auth/token/revoke-self'):
            token = 'fixture'
        if path == 'auth/userpass/login/fixture' and body == {'password': 'fixture'}:
            return {'auth': {'client_token': 'fixture'}}
        if token != 'fixture':
            raise worker.Failure('permission')
        if path == 'sys/control-group/request':
            if self.scenario == 'tls':
                raise worker.Failure('tls')
            return {'data': {'request_path': 'kv/data/approval/operator/test',
                             'request_entity': {'name': self.scenario, 'id': '00000000-0000-4000-8000-000000000001'},
                             'request_operation': 'read', 'approved': False}}
        if path == 'sys/control-group/authorize':
            return {'data': {'approved': True}}
        if path == 'auth/token/revoke-self':
            return {}
        raise worker.Failure('invalid')


worker.Client = FixtureClient
worker.main()
