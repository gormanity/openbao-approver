#!/usr/bin/python3
"""Private pipe worker. Fixed API surface; never emits credentials or raw responses."""
import datetime, http.client, ipaddress, json, pathlib, re, socket, ssl, sys, time, uuid

class Failure(Exception):
    def __init__(self, code): self.code = code

def accessor(value):
    if isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9]{24}(?:\.[A-Za-z0-9]{6})?', value): return value
    return entity_id(value)

def entity_id(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9a-fA-F-]{36}', value): raise Failure('invalid')
    try:
        if str(uuid.UUID(value)) != value.lower(): raise ValueError()
    except ValueError: raise Failure('invalid') from None
    return value.lower()

def metadata(data, namespace=None):
    # Do not forward request_data, authorizations, tokens, or unknown fields.
    try:
        path, operation, entity = data['request_path'], data['request_operation'], data['request_entity']
        if 'id' in entity and 'ID' in entity and entity['id'] != entity['ID']: raise Failure('metadata')
        name, identity = entity['name'], entity.get('id', entity.get('ID'))
        if namespace:
            suffix = entity.get('namespace_id')
            if (not isinstance(suffix, str) or not re.fullmatch(r'[A-Za-z0-9]{6}', suffix)
                    or not isinstance(identity, str) or not identity.endswith('.' + suffix)):
                raise Failure('metadata')
            identity = entity_id(identity[:-7]) + '.' + suffix
        else:
            identity = entity_id(identity)
        mount = 'secrets' if namespace else 'kv'
        if not isinstance(path, str) or not re.fullmatch(mount + r'/data/approval/[a-zA-Z0-9_-]+/[a-zA-Z0-9_./-]+', path) or '..' in path.split('/') or len(path) > 256: raise Failure('metadata')
        if namespace:
            path = namespace + '/' + path
            if len(path) > 256: raise Failure('metadata')
        if operation != 'read' or not isinstance(name, str) or not 1 <= len(name) <= 128 or any(ord(c) < 32 or ord(c) > 126 for c in name): raise Failure('metadata')
        if type(data['approved']) is not bool: raise Failure('metadata')
        return {'path': path, 'operation': operation, 'entityID': identity, 'entityName': name, 'approved': data['approved']}
    except (KeyError, TypeError): raise Failure('metadata') from None

class Connection(http.client.HTTPSConnection):
    def __init__(self, config):
        self.address = str(ipaddress.ip_address(config['address']))
        host = config['hostname']
        if not re.fullmatch(r'[a-zA-Z0-9.-]+', host) or not 1 <= config['port'] <= 65535: raise Failure('configuration')
        super().__init__(host, config['port'], timeout=8, context=ssl.create_default_context())
    def connect(self):
        sock = socket.create_connection((self.address, self.port), self.timeout)
        try: self.sock = self._context.wrap_socket(sock, server_hostname=self.host)
        except Exception:
            sock.close(); raise

class Client:
    def __init__(self, config): self.config = config
    def api(self, path, body, token=None):
        # Paths are internal constants only; no URL/path from handoff is used here.
        connection = Connection(self.config)
        headers = {'Content-Type': 'application/json'}
        if token: headers['X-Vault-Token'] = token
        try:
            connection.request('POST', '/v1/' + path, json.dumps(body), headers)
            response = connection.getresponse()
            raw = response.read(65537)
            if len(raw) > 65536: raise Failure('response')
            if response.status == 403: raise Failure('permission')
            if response.status in (400, 404): raise Failure('unavailable')
            if not 200 <= response.status < 300: raise Failure('offline')
            return json.loads(raw) if raw else {}
        except ssl.SSLError: raise Failure('tls') from None
        except (OSError, http.client.HTTPException): raise Failure('offline') from None
        except (ValueError, TypeError): raise Failure('response') from None
        finally: connection.close()

def transact(payload, client, config, clock=time.time):
    allowed = {'namespace', 'action', 'accessor', 'password', 'expected', 'deadline'}
    if set(payload) - allowed or payload.get('action') not in ('inspect', 'review', 'approve'): raise Failure('invalid')
    key = accessor(payload.get('accessor'))
    password = payload.get('password')
    if not isinstance(password, str) or not 1 <= len(password) <= 4096: raise Failure('invalid')
    deadline = payload.get('deadline')
    if not isinstance(deadline, (float, int)) or not clock() < deadline <= clock() + 301: raise Failure('expired')
    username = config['username']
    if payload['action'] == 'inspect':
        reader = config.get('readerUsername', 'metadata-reader')
        if not isinstance(reader, str) or reader.lower() == username.lower(): raise Failure('configuration')
        username = reader
    if payload['action'] == 'inspect' and payload.get('expected') is not None: raise Failure('invalid')
    if not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', username): raise Failure('configuration')
    namespace = payload.get('namespace')
    if namespace is not None and (not isinstance(namespace, str) or
            not re.fullmatch(r'[a-z][a-z0-9-]{0,62}', namespace) or
            namespace in {'root','sys','audit','auth','cubbyhole','identity','kv','secrets'}):
        raise Failure('invalid')
    if ('.' in key) != bool(namespace): raise Failure('invalid')
    prefix = namespace + '/' if namespace else ''
    token = client.api(prefix + 'auth/userpass/login/' + username, {'password': password})['auth']['client_token']
    result = None
    try:
        data = client.api(prefix + 'sys/control-group/request', {'accessor': key}, token)['data']
        fresh = metadata(data, namespace)
        if namespace and not fresh['entityID'].endswith(key[-7:]): raise Failure('metadata')
        if clock() >= deadline: raise Failure('expired')
        if payload['action'] == 'approve':
            expected = payload.get('expected')
            if not isinstance(expected, dict) or set(expected) != set(fresh) or expected != fresh or fresh['approved']: raise Failure('changed')
            try: authorization = client.api(prefix + 'sys/control-group/authorize', {'accessor': key}, token)
            except Failure: raise Failure('uncertain') from None
            if type(authorization.get('data', {}).get('approved')) is not bool: raise Failure('uncertain')
            # Do not label a multi-factor partial authorization as Approved.
            fresh['approved'] = authorization['data']['approved']
        result = {'ok': True, 'metadata': fresh, 'warning': None}
    finally:
        try: client.api(prefix + 'auth/token/revoke-self', {}, token)
        except Exception:
            if result is not None: result['warning'] = 'revocation'
            else: raise Failure('revocation') from None
    return result

def main():
    try:
        config = json.loads(pathlib.Path(__file__).with_name('endpoint.json').read_text())
        raw = sys.stdin.buffer.read(16385)
        if len(raw) > 16384: raise Failure('invalid')
        result = transact(json.loads(raw), Client(config), config)
    except Failure as error: result = {'ok': False, 'error': error.code}
    except Exception: result = {'ok': False, 'error': 'unavailable'}
    sys.stdout.write(json.dumps(result))

if __name__ == '__main__': main()
