"""Root-private configuration and crash-recoverable native-sleep evidence."""

from contextlib import contextmanager
import hashlib
import hmac
import json
import os
from pathlib import Path
import socket
import stat
import tempfile
import time


CONFIG = Path('/etc/emacsos-deep-wake-code.json')
DIRECTORY = Path('/run/emacsos-deep-wake')
POWER = Path('/sys/power')
BOOT_ID = Path('/proc/sys/kernel/random/boot_id')
OWNER_UID = 0
SYMBOLS = (116, 115, 114)


def private_read(path):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != OWNER_UID
                or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
            raise ValueError('unsafe private wake-code state')
        data = os.read(fd, 4097)
        if len(data) > 4096:
            raise ValueError('private wake-code state is too large')
        try:
            return json.loads(data)
        except (ValueError, UnicodeError):
            raise ValueError('invalid private wake-code state') from None
    finally:
        os.close(fd)


def safe_parent(path):
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != OWNER_UID
            or info.st_mode & 0o022):
        raise ValueError('unsafe wake-code state directory')


def initialize():
    safe_parent(DIRECTORY.parent)
    DIRECTORY.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(DIRECTORY, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        info = os.fstat(fd)
        if info.st_uid != OWNER_UID or info.st_mode & 0o022:
            raise ValueError('unsafe wake-code state directory')
        # The UI user must stat the lock marker, but cannot list or read state.
        # Explicit chmod also repairs an existing 0700 directory under umask 077.
        os.fchmod(fd, 0o711)
    finally:
        os.close(fd)


def atomic_write(path, value):
    safe_parent(path.parent)
    fd, temporary = tempfile.mkstemp(prefix='.wake-code-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream, separators=(',', ':'))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        try:
            os.fsync(parent)
        finally:
            os.close(parent)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def configuration():
    safe_parent(CONFIG.parent)
    try:
        value = private_read(CONFIG)
    except FileNotFoundError:
        return None
    if (not isinstance(value, dict) or set(value) != {'version', 'length', 'salt', 'digest'}
            or value['version'] != 1 or type(value['length']) is not int
            or not 1 <= value['length'] <= 32):
        raise ValueError('invalid wake-code configuration')
    try:
        valid = len(bytes.fromhex(value['salt'])) == 16 and len(bytes.fromhex(value['digest'])) == 32
    except (TypeError, ValueError):
        valid = False
    if not valid:
        raise ValueError('invalid wake-code verifier')
    return value


def digest(sequence, salt):
    if not 1 <= len(sequence) <= 32 or any(key not in SYMBOLS for key in sequence):
        raise ValueError('invalid physical code sequence')
    return hashlib.scrypt(bytes(SYMBOLS.index(key) for key in sequence),
                          salt=salt, n=16384, r=8, p=1, dklen=32)


def enroll(sequence):
    salt = os.urandom(16)
    value = {'version': 1, 'length': len(sequence), 'salt': salt.hex(),
             'digest': digest(sequence, salt).hex()}
    atomic_write(CONFIG, value)


def verify(sequence, config):
    return (len(sequence) == config['length'] and
            hmac.compare_digest(digest(sequence, bytes.fromhex(config['salt'])),
                                bytes.fromhex(config['digest'])))


def clock():
    before = time.monotonic_ns()
    boot = time.clock_gettime_ns(time.CLOCK_BOOTTIME)
    after = time.monotonic_ns()
    return {'before': before, 'boot': boot, 'after': after}


def positive_sleep(before, after):
    # Each bracket contains the actual boot-minus-monotonic offset. Strictly
    # disjoint brackets prove suspended time without a guessed duration cutoff.
    return after['boot'] - after['after'] > before['boot'] - before['before']


def counter():
    value = (POWER / 'suspend_stats/success').read_text().strip()
    if len(value) > 20 or not value.isdecimal():
        raise ValueError('native suspend success counter is unavailable')
    return int(value)


def require_deep():
    if '[deep]' not in (POWER / 'mem_sleep').read_text().split():
        raise ValueError('deep suspend is not selected')
    debug = POWER / 'pm_test'
    if debug.exists() and '[none]' not in debug.read_text().split():
        raise ValueError('kernel suspend debugging is enabled')


def resolve():
    """Caller owns the stable display lock; a pending request is not a lock."""
    path = DIRECTORY / 'state'
    try:
        record = private_read(path)
    except FileNotFoundError:
        return False
    if record.get('status') == 'locked':
        return True
    if record.get('status') != 'pending':
        raise ValueError('unknown wake-code lock state')
    if record.get('boot_id') != BOOT_ID.read_text().strip():
        raise ValueError('wake-code evidence belongs to a different boot')
    current = counter()
    if record.get('was_locked'):
        locked = True
    elif current == record['success']:
        locked = False
    elif current == record['success'] + 1:
        require_deep()
        locked = positive_sleep(record['clock'], clock())
    else:
        raise ValueError('ambiguous native-sleep outcome')
    if locked:
        locked_record = {'status': 'locked'}
        if 'input_after_ns' in record:
            locked_record['input_after_ns'] = record['input_after_ns']
        atomic_write(path, locked_record)
    else:
        path.unlink()
    return locked


def input_boundary():
    """Keep the native-entry cutoff across normal and dead-writer resolution."""
    record = private_read(DIRECTORY / 'state')
    if record.get('status') != 'locked':
        raise ValueError('native sleep outcome is not resolved')
    boundary = record.get('input_after_ns')
    if type(boundary) is int and boundary >= 0:
        return boundary
    # Older per-boot records cannot prove which queued packets followed entry.
    # Fail closed for that backlog; a new deliberate press can still retry.
    return time.monotonic_ns()


def rpc(operation, **fields):
    initialize()
    path = DIRECTORY / 'control'
    info = path.lstat()
    if (not stat.S_ISSOCK(info.st_mode) or info.st_uid != OWNER_UID
            or stat.S_IMODE(info.st_mode) != 0o600):
        raise ValueError('trusted wake-code owner is unavailable')
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(5)
        client.connect(str(path))
        client.sendall(json.dumps({'operation': operation, **fields}).encode() + b'\n')
        reply = bytearray()
        while not reply.endswith(b'\n'):
            data = client.recv(513 - len(reply))
            if not data or len(reply) + len(data) > 512:
                raise ValueError('wake-code owner returned no bounded result')
            reply.extend(data)
        result = json.loads(reply)
        if result != {'ok': True}:
            raise ValueError('wake-code owner could not complete the request')


@contextmanager
def native_sleep():
    """Yield an entry marker under the writer's locks, held through mem write."""
    if configuration() is None:
        yield lambda: None
        return
    initialize()
    require_deep()
    previous = resolve()
    baseline = counter()
    try:
        rpc('prepare')  # This must never acquire the native writer's locks.
        atomic_write(DIRECTORY / 'state', {'status': 'pending', 'was_locked': previous,
                     'clock': clock(), 'success': baseline,
                     'boot_id': BOOT_ID.read_text().strip()})
        def entering():
            record = private_read(DIRECTORY / 'state')
            record['input_after_ns'] = time.monotonic_ns()
            atomic_write(DIRECTORY / 'state', record)
        yield entering
    finally:
        # A killed writer leaves the pending record for later locked resolution.
        locked = resolve()
        rpc('resume', locked=locked)
