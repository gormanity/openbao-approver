"""Private nonsecret request delivery. Receipt is never release authorization."""
import json, os, pathlib, re, stat, subprocess, time, unicodedata, uuid

DIRECTORY = pathlib.Path.home() / 'Library/Application Support/OpenBao Approver/cancelled'

def validate(value):
    if isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9]{24}(?:\.[A-Za-z0-9]{6})?', value): return value
    if not isinstance(value, str) or not re.fullmatch(r'[0-9a-fA-F-]{36}', value): raise RuntimeError('Invalid approval accessor')
    try:
        if str(uuid.UUID(value)) != value.lower(): raise ValueError()
    except ValueError: raise RuntimeError('Invalid approval accessor') from None
    return value.lower()

def receipt_name(value):
    key = validate(value)
    return 'opaque-' + key.encode('ascii').hex() if len(key) in (24, 31) else key

def request_context(reason, field, command, directory, *, credential_path=None):
    context = dict(reason=reason, field=field, command=command, directory=directory)
    if credential_path is not None: context['credentialPath'] = credential_path
    validate_context(context)
    return context

def validate_context(context):
    limits = dict(reason=240, field=64, command=512, directory=512)
    if not isinstance(context, dict) or set(context) not in (set(limits), set(limits) | {'credentialPath'}):
        raise RuntimeError('Invalid request context')
    for key, limit in limits.items():
        value = context[key]
        if (not isinstance(value, str) or not value or len(value.encode('utf-8')) > limit or
            any(unicodedata.category(c) in ('Cc', 'Cf', 'Zl', 'Zp') or
                ord(c) in (0x202a, 0x202b, 0x202c, 0x202d, 0x202e, 0x2066, 0x2067, 0x2068, 0x2069) for c in value)):
            raise RuntimeError('Invalid request context')
    if not context['directory'].startswith('/'):
        raise RuntimeError('Working directory must be absolute')
    if 'credentialPath' in context:
        path = context['credentialPath']
        if (not isinstance(path, str) or not (path.startswith('kv/data/approval/') or
                re.fullmatch(r'[a-z][a-z0-9-]{0,62}/secrets/data/approval/[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-][A-Za-z0-9_.-]*)+', path)) or len(path.encode('utf-8')) > 256 or
            '..' in path.split('/') or any(ord(c) < 33 or ord(c) >= 127 for c in path)):
            raise RuntimeError('Invalid credential path')

def private_directory(directory):
    try: directory.mkdir(mode=0o700)
    except FileExistsError: pass
    st = directory.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077:
        raise RuntimeError('Unsafe approval request directory')
    return os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)

def read_receipt(folder, name):
    try: fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    except FileNotFoundError: return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077 or st.st_size > 1024:
            raise RuntimeError('Unsafe delivery receipt')
        try: return json.loads(os.read(fd, 1025))
        except (ValueError, UnicodeError): raise RuntimeError('Invalid delivery receipt') from None
    finally: os.close(fd)

def handoff(value, app, *, context, mode='live', timeout=8):
    key = validate(value)
    app = pathlib.Path(app)
    if not app.is_absolute() or app.suffix != '.app' or not app.is_dir(): raise RuntimeError('Approver app must be an installed absolute .app path')
    if mode not in ('demo', 'live'): raise RuntimeError('Invalid approval mode')
    validate_context(context)
    directory = app.parent / 'demo-requests' if mode == 'demo' else DIRECTORY.parent / 'live-requests'
    if mode == 'live':
        parent = private_directory(DIRECTORY.parent); os.close(parent)
    folder = private_directory(directory)
    nonce = str(uuid.uuid4())
    packet = dict(version=1, accessor=key, nonce=nonce, mode=mode, context=context)
    try:
        fd = os.open(nonce + '.pending', os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=folder)
        data = json.dumps(packet, ensure_ascii=False).encode('utf-8')
        with os.fdopen(fd, 'wb') as stream: stream.write(data)
        os.rename(nonce + '.pending', nonce + '.request', src_dir_fd=folder, dst_dir_fd=folder)
        # Wake only this bundle, with no context/credential in launch arguments.
        # Delivery can succeed to a running app even when Launch Services fails.
        try:
            launch = ['/usr/bin/open', '-a', str(app)]
            if mode == 'live':
                launch.extend(['--args', '--live'])
            subprocess.run(launch, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=3, check=False)
        except (OSError, subprocess.TimeoutExpired): pass
        cutoff = time.monotonic() + timeout
        while time.monotonic() < cutoff:
            receipt = read_receipt(folder, nonce + '.receipt')
            if receipt is not None:
                expected = dict(version=1, accessor=key, nonce=nonce, mode=mode, status='received')
                if receipt != expected: raise RuntimeError('Approver rejected delivery; no command was started')
                return packet
            time.sleep(0.1)
        raise RuntimeError('No app acknowledgment in ' + mode + ' mode; start the updated app' +
                           (' with --live' if mode == 'live' else ' in demo mode') + '. No command was started')
    finally:
        # Timed-out packets must not arrive later. The UI owns its accepted copy.
        for suffix in ('.pending', '.request', '.receipt'):
            try: os.unlink(nonce + suffix, dir_fd=folder)
            except FileNotFoundError: pass
        os.close(folder)

def cancelled(value, directory=DIRECTORY):
    key = receipt_name(value)
    for part in (directory.parent, directory):
        try: st = part.lstat()
        except FileNotFoundError: return False
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077: raise RuntimeError('Unsafe approval cancellation directory')
    folder = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try: fd = os.open(key, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
        except FileNotFoundError: return False
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077: raise RuntimeError('Unsafe approval cancellation receipt')
            if os.read(fd, 8) != b'denied\n': raise RuntimeError('Invalid approval cancellation receipt')
            return True
        finally: os.close(fd)
    finally: os.close(folder)
