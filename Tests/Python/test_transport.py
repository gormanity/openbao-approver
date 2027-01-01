import uuid
import copy, importlib.util, json, pathlib, ssl, subprocess, unittest
from unittest.mock import patch, MagicMock
ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('transport', ROOT / 'Resources/transport.py')
t = importlib.util.module_from_spec(spec); spec.loader.exec_module(t)
KEY = str(uuid.uuid4())
CONFIG = {'username': 'approver', 'hostname': 'bao.example.test', 'address': '127.0.0.1', 'port': 8200}
SERVER = {'request_path': 'kv/data/approval/operator/synthetic', 'request_operation': 'read', 'request_entity': {'id': KEY, 'name': 'Server agent'}, 'approved': False, 'request_data': {'password': 'SENSITIVE_SENTINEL'}, 'token': 'SENSITIVE_SENTINEL'}
class MockAPI:
    def __init__(self, data=None, failure=None): self.data = copy.deepcopy(data or SERVER); self.failure = failure; self.calls = []
    def api(self, path, body, token=None):
        self.calls.append((path, body, token))
        if path == self.failure: raise t.Failure('offline')
        if path.startswith('auth/userpass/login/'): return {'auth': {'client_token': 'PRIVATE_TOKEN_SENTINEL'}}
        if path == 'sys/control-group/request': return {'data': self.data}
        if path == 'sys/control-group/authorize': return {'data': {'approved': True}}
        if path == 'auth/token/revoke-self': return {}
        raise AssertionError('Unexpected endpoint')
def payload(action='review'):
    return {'action': action, 'accessor': KEY, 'password': 'PRIVATE_PASSWORD_SENTINEL', 'deadline': 1200, **({'expected': t.metadata(SERVER)} if action == 'approve' else {})}
class TransportTests(unittest.TestCase):
    def testInspectionUsesSeparateIdentity(self):
        client = MockAPI()
        t.transact(payload('inspect'), client, dict(CONFIG, readerUsername='inspector'), clock=lambda: 1000)
        self.assertEqual([x[0] for x in client.calls], ['auth/userpass/login/inspector',
                         'sys/control-group/request', 'auth/token/revoke-self'])
        with self.assertRaises(t.Failure):
            t.transact(payload('inspect'), client, dict(CONFIG, readerUsername='APPROVER'), clock=lambda: 1000)
        self.assertEqual(len(client.calls), 3)

    def testMetadataRedaction(self):
        client = MockAPI(); result = t.transact(payload(), client, CONFIG, clock=lambda: 1000)
        encoded = json.dumps(result)
        for sentinel in ('PRIVATE_PASSWORD_SENTINEL', 'PRIVATE_TOKEN_SENTINEL', 'SENSITIVE_SENTINEL', 'request_data'): self.assertNotIn(sentinel, encoded)
        self.assertEqual(result['metadata']['entityName'], 'Server agent')
        self.assertEqual(client.calls[-1][0], 'auth/token/revoke-self')
    def testUppercaseServerEntityID(self):
        data = copy.deepcopy(SERVER); data['request_entity']['ID'] = data['request_entity'].pop('id')
        result = t.transact(payload(), MockAPI(data), CONFIG, clock=lambda: 1000)
        self.assertEqual(result['metadata']['entityID'], KEY)
    def testConflictingServerEntityIDFailsClosed(self):
        data = copy.deepcopy(SERVER); data['request_entity']['ID'] = '00000000-0000-4000-8000-000000000001'
        client = MockAPI(data)
        with self.assertRaises(t.Failure): t.transact(payload('approve'), client, CONFIG, clock=lambda: 1000)
        self.assertNotIn('sys/control-group/authorize', [c[0] for c in client.calls])
    def testOpaqueAccessorPreservesCaseAndEntityIDsRemainUUIDs(self):
        p = payload('approve'); p['accessor'] = 'AbCdEfGhIjKlMnOpQrStUvWx'
        client = MockAPI(); result = t.transact(p, client, CONFIG, clock=lambda: 1000)
        self.assertTrue(result['metadata']['approved'])
        calls = [call for call in client.calls if call[0].startswith('sys/control-group/')]
        self.assertTrue(all(call[1]['accessor'] == p['accessor'] for call in calls))
        data = copy.deepcopy(SERVER); data['request_entity']['id'] = p['accessor']
        with self.assertRaises(t.Failure): t.metadata(data)
    def testApprovalRechecksBeforeAuthorize(self):
        client = MockAPI(); result = t.transact(payload('approve'), client, CONFIG, clock=lambda: 1000)
        self.assertTrue(result['metadata']['approved'])
        self.assertEqual([c[0] for c in client.calls], ['auth/userpass/login/approver', 'sys/control-group/request', 'sys/control-group/authorize', 'auth/token/revoke-self'])
    def testFabricatedMetadataCannotApprove(self):
        for field, value in [('path', 'kv/data/approval/operator/fake'), ('entityName', 'Forged'), ('entityID', '00000000-0000-4000-8000-000000000001'), ('operation', 'update')]:
            p = payload('approve'); p['expected'][field] = value; client = MockAPI()
            with self.assertRaises(t.Failure) as error: t.transact(p, client, CONFIG, clock=lambda: 1000)
            self.assertEqual(error.exception.code, 'changed'); self.assertNotIn('sys/control-group/authorize', [c[0] for c in client.calls])
            self.assertEqual(client.calls[-1][0], 'auth/token/revoke-self')
    def testUnknownInputRejectedBeforeLogin(self):
        for field in ['endpoint', 'token', 'path', 'command', 'wrapping_token']:
            p = payload(); p[field] = 'injected'; client = MockAPI()
            with self.assertRaises(t.Failure): t.transact(p, client, CONFIG, clock=lambda: 1000)
            self.assertEqual(client.calls, [])
    def testInvalidMetadataNeverAuthorizes(self):
        for field, value in [('request_operation', 'delete'), ('request_path', 'kv/data/owner-only/synthetic'), ('approved', 'false')]:
            data = copy.deepcopy(SERVER); data[field] = value; client = MockAPI(data)
            with self.assertRaises(t.Failure): t.transact(payload('approve'), client, CONFIG, clock=lambda: 1000)
            self.assertNotIn('sys/control-group/authorize', [c[0] for c in client.calls])
    def testExpiredBeforeAndAfterLogin(self):
        client = MockAPI()
        with self.assertRaises(t.Failure): t.transact(payload('approve'), client, CONFIG, clock=lambda: 1300)
        self.assertEqual(client.calls, [])
        times = iter([1000, 1000, 1200]); client = MockAPI()
        with self.assertRaises(t.Failure): t.transact(payload('approve'), client, CONFIG, clock=lambda: next(times))
        self.assertEqual(client.calls[-1][0], 'auth/token/revoke-self')
        self.assertNotIn('sys/control-group/authorize', [c[0] for c in client.calls])
    def testOfflineRevokeAndNoApproval(self):
        client = MockAPI(failure='sys/control-group/request')
        with self.assertRaises(t.Failure): t.transact(payload('approve'), client, CONFIG, clock=lambda: 1000)
        self.assertEqual(client.calls[-1][0], 'auth/token/revoke-self')
    def testLostAuthorizationResponseIsUncertain(self):
        client = MockAPI(failure='sys/control-group/authorize')
        with self.assertRaises(t.Failure) as error: t.transact(payload('approve'), client, CONFIG, clock=lambda: 1000)
        self.assertEqual(error.exception.code, 'uncertain')
        self.assertEqual(client.calls[-1][0], 'auth/token/revoke-self')
    def testRevocationFailurePreservesKnownApprovedState(self):
        client = MockAPI(failure='auth/token/revoke-self')
        result = t.transact(payload('approve'), client, CONFIG, clock=lambda: 1000)
        self.assertTrue(result['metadata']['approved']); self.assertEqual(result['warning'], 'revocation')
    def testPartialAuthorizationNotLabelledApproved(self):
        class Partial(MockAPI):
            def api(self, path, body, token=None):
                result = super().api(path, body, token)
                return {'data': {'approved': False}} if path == 'sys/control-group/authorize' else result
        result = t.transact(payload('approve'), Partial(), CONFIG, clock=lambda: 1000)
        self.assertFalse(result['metadata']['approved'])
    def testTLSPinsAddressAndCanonicalName(self):
        context = ssl.create_default_context()
        self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED); self.assertTrue(context.check_hostname)
        connection = t.Connection(CONFIG)
        sock = MagicMock()
        with patch.object(t.socket, 'create_connection', return_value=sock) as connect, patch.object(connection._context, 'wrap_socket', side_effect=ssl.SSLCertVerificationError('SECRET_SERVER_ERROR')) as wrap:
            with self.assertRaises(ssl.SSLCertVerificationError): connection.connect()
            self.assertEqual(connect.call_args.args[0], ('127.0.0.1', 8200)); self.assertEqual(wrap.call_args.kwargs['server_hostname'], 'bao.example.test')
            sock.close.assert_called_once()
    def testTLSFailureIsRedacted(self):
        with patch.object(t.Connection, 'request', side_effect=ssl.SSLCertVerificationError('SECRET_SERVER_ERROR')):
            with self.assertRaises(t.Failure) as error: t.Client(CONFIG).api('sys/control-group/request', {'accessor': KEY})
            self.assertEqual(error.exception.code, 'tls'); self.assertNotIn('SECRET_SERVER_ERROR', str(error.exception))
    def testRedirectFailsClosed(self):
        fake = MagicMock(); fake.getresponse.return_value.status = 307; fake.getresponse.return_value.read.return_value = b'{}'
        with patch.object(t, 'Connection', return_value=fake):
            with self.assertRaises(t.Failure): t.Client(CONFIG).api('sys/control-group/request', {'accessor': KEY})
        self.assertEqual(fake.request.call_count, 1)
    def testMalformedResponseRedacted(self):
        fake = MagicMock(); fake.getresponse.return_value.status = 200; fake.getresponse.return_value.read.return_value = b'SECRET_SERVER_ERROR'
        with patch.object(t, 'Connection', return_value=fake):
            with self.assertRaises(t.Failure) as error: t.Client(CONFIG).api('sys/control-group/request', {'accessor': KEY})
        self.assertEqual(error.exception.code, 'response')
