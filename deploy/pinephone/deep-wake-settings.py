"""Fixed privileged setup/admin entries; code symbols come only from evdev."""

import fcntl
import json
import os
from pathlib import Path
import pwd
import runpy
import shlex
import select
import socket
import stat
import struct
import subprocess
import sys
import time


ROOT = Path('/usr/local/share/emacsos-openrc')


def main():
    if os.geteuid() != 0 or len(sys.argv) != 2 or sys.argv[1] not in (
            'settings', 'status', 'admin-disable', 'admin-change'):
        raise ValueError('fixed root settings entry is required')
    state = runpy.run_path(str(ROOT / 'deep-wake-state.py'))
    state['initialize']()
    operation = sys.argv[1]
    if operation in ('admin-disable', 'status'):
        request = {'operation': operation}
    else:
        deadline = time.monotonic() + (30 if operation == 'admin-change' else 3)
        line = bytearray()
        while not line.endswith(b'\n'):
            ready, _, _ = select.select([0], [], [], max(0, deadline - time.monotonic()))
            if not ready:
                raise ValueError('settings request timed out')
            data = os.read(0, 129 - len(line))
            if not data or len(line) + len(data) > 128:
                raise ValueError('bounded settings request is required')
            line.extend(data)
        request = json.loads(line)
        if (not isinstance(request, dict) or set(request) != {'operation', 'length'}
                or request['operation'] not in ('enroll', 'remove')
                or type(request['length']) is not int or not 1 <= request['length'] <= 32):
            raise ValueError('invalid settings request')
        if operation == 'admin-change':
            request['operation'] = operation
    control = state['DIRECTORY'] / 'control'
    if control.exists():
        info = control.lstat()
        if (not stat.S_ISSOCK(info.st_mode) or info.st_uid != 0
                or stat.S_IMODE(info.st_mode) != 0o600):
            raise ValueError('trusted settings owner is unavailable')
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            try:
                client.connect(str(control))
            except ConnectionRefusedError:
                if operation == 'status':
                    print('Owner unavailable; saved protection is unconfirmed.' if state['configuration']()
                          else 'Wake-code protection: disabled', flush=True)
                    return
                if operation == 'admin-disable':
                    offline_disable(state)
                else:
                    # Standalone capture still takes the singleton and rejects
                    # ordinary changes while a resume lock remains.
                    standalone(state, request)
                return
            client.sendall(json.dumps(request).encode() + b'\n')
            deadline = time.monotonic() + 130
            buffer = bytearray()
            readers = [client] if operation in ('admin-disable', 'status') else [client, sys.stdin.buffer]
            while True:
                ready, _, _ = select.select(readers, [], [], max(0, deadline - time.monotonic()))
                if not ready:
                    raise TimeoutError('settings owner timed out')
                if sys.stdin.buffer in ready:
                    raise ValueError('settings canceled')
                if client in ready:
                    data = client.recv(1024)
                    if not data:
                        raise ValueError('settings owner disconnected')
                    buffer.extend(data)
                    while b'\n' in buffer:
                        line, _, rest = buffer.partition(b'\n')
                        buffer[:] = rest
                        if len(line) > 1024:
                            raise ValueError('oversized settings feedback')
                        result = json.loads(line)
                        if set(result) == {'progress'} and isinstance(result['progress'], str):
                            print(result['progress'], flush=True)
                        elif result == {'ok': True}:
                            print('Wake-code settings saved.', flush=True)
                            return
                        elif operation == 'status' and result.get('ok') is True and result.get('status') in ('active', 'locked', 'disabled'):
                            print('Wake-code protection: ' + result['status'], flush=True)
                            return
                        else:
                            raise ValueError('settings did not complete')
                    if len(buffer) > 1024:
                        raise ValueError('oversized settings feedback')
    elif operation == 'status':
        configured = state['configuration']() is not None
        print('Saved, pending a safe UI restart; ordinary blank wake still opens the phone and deep sleep is temporarily refused.'
              if configured else 'Wake-code protection: disabled', flush=True)
    elif operation == 'admin-disable':
        offline_disable(state)
    else:
        standalone(state, request)


def offline_disable(state):
    """Authenticated root recovery must also work after owner death."""
    monitor = runpy.run_path(str(ROOT / 'power-monitor'))
    singleton = monitor['locked_file'](str(state['DIRECTORY'] / 'owner.lock'), 0, create=True)
    user = pwd.getpwnam('emacsos-lab')
    display = (monitor['locked_file']('/run/emacsos-power-state.lock', user.pw_uid)
               if os.path.lexists('/run/emacsos-power-state.lock') else None)
    try:
        state['CONFIG'].unlink(missing_ok=True)
        (state['DIRECTORY'] / 'state').unlink(missing_ok=True)
        owner = runpy.run_path(str(ROOT / 'deep-wake-owner.py'))
        owner['RedPulse'](state, lambda *_: None)
    finally:
        if display is not None:
            os.close(display)
        os.close(singleton)
    print('Code disabled. Recover the display with an authenticated UI restart after preserving drafts.', flush=True)


def standalone(state, request):
    """Handle pending setup/removal or offline administrative code replacement."""
    admin = request['operation'] == 'admin-change'
    marker = state['DIRECTORY'] / 'state'
    if marker.exists() and not admin:
        raise ValueError('unlock before changing wake-code settings')
    monitor = runpy.run_path(str(ROOT / 'power-monitor'))
    owner = runpy.run_path(str(ROOT / 'deep-wake-owner.py'))
    policy = runpy.run_path(str(ROOT / 'deep-wake-code.py'))
    monitor['require_capability']()
    user = pwd.getpwnam('emacsos-lab')
    singleton = monitor['locked_file'](str(state['DIRECTORY'] / 'owner.lock'), 0, create=True)
    if request['operation'] != 'remove':
        script = ("import gi; gi.require_version('Gdk','3.0'); gi.require_version('Gtk','3.0'); "
                  "gi.require_version('GtkSessionLock','0.1'); from gi.repository import GtkSessionLock; "
                  "assert callable(GtkSessionLock.prepare_lock)")
        checked = subprocess.run(['/usr/bin/timeout', '--foreground', '-s', 'TERM', '-k', '1', '5',
                    '/bin/su', '-s', '/bin/sh', user.pw_name, '-c',
                    'exec /usr/bin/python3 -I -c ' + shlex.quote(script)],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if checked.returncode:
            os.close(singleton)
            print('Wake-code setup needs the GTK Session Lock runtime library and Python bindings. No settings were changed.', file=sys.stderr)
            raise SystemExit(1)
    descriptors = []
    guard = select.epoll()
    wake = os.eventfd(1, os.EFD_CLOEXEC)
    guard.register(wake, select.EPOLLIN | (1 << 29))
    def complete(sequence):
        if activity is not None:
            activity.wait(timeout=7)
        if select.select([sys.stdin.buffer], [], [], 0)[0]:
            raise ValueError('settings canceled')
        held = monitor['locked_file']('/run/emacsos-power-state.lock', user.pw_uid)
        try:
            if marker.exists() and not admin:
                raise ValueError('phone became locked during setup')
            if sequence is None:
                state['CONFIG'].unlink(missing_ok=True)
            else:
                state['enroll'](sequence)
        finally:
            os.close(held)
    activity = None
    def progress(text):
        nonlocal activity
        print(text, flush=True)
        if not marker.exists() and (activity is None or activity.poll() is not None):
            if activity is not None:
                activity.wait()
            activity = subprocess.Popen(['/usr/bin/timeout', '--foreground', '-s', 'TERM', '-k', '1', '5',
                        '/usr/local/sbin/emacsos-openrc-suspend', 'activity'],
                        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL, close_fds=True)
    try:
        descriptors.append(owner['volume_device']())
        for path in Path('/sys/class/input').glob('event*/device/name'):
            if path.read_text().strip() == 'axp20x-pek':
                fd = os.open('/dev/input/' + path.parents[1].name,
                             os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
                descriptors.append(fd)
                monitor['verify_input'](fd, 'axp20x-pek', 116)
        if len(descriptors) != 2:
            raise ValueError('physical power input is absent or ambiguous')
        buttons = set()
        for fd in descriptors:
            fcntl.ioctl(fd, 0x400445a0, struct.pack('i', 1))
            fcntl.ioctl(fd, owner['GRAB'], 1)
            keys = int.from_bytes(fcntl.ioctl(fd, 0x80604518, bytes(96)), 'little')
            buttons.update(key for key in (114, 115, 116) if keys & 1 << key)
        entry = policy['Enrollment'](request['length'], request['operation'] == 'remove',
                                    time.monotonic(), progress, complete)
        entry.buttons.update(buttons)
        while entry.phase != 'done':
            now = time.monotonic()
            entry.tick(now)
            wait = max(0, entry.deadline - now)
            if entry.phase == 'presence' and entry.hold is not None:
                wait = min(wait, max(0, entry.hold + 2 - now))
            ready, _, _ = select.select([*descriptors, sys.stdin.buffer], [], [], wait)
            if sys.stdin.buffer in ready:
                raise ValueError('settings canceled')
            for _fd, event in owner['read_packets'](descriptors):
                entry.packets(owner['EVENT'].pack(*event), event[0] + event[1] / 1_000_000)
        if request['operation'] == 'remove':
            message = 'Wake code removed. Ordinary wake and deep sleep resume immediately.'
        elif admin and marker.exists():
            message = 'New code saved; the phone remains locked. Preserve recoverable drafts, then use an authenticated UI restart and check status before trying the new code.'
        else:
            message = 'Saved, not active until UI restart. Ordinary blank wake still opens the phone; deep sleep is temporarily prevented and uses more battery. Preserve drafts before a safe UI restart, then check status.'
        print(message, flush=True)
    finally:
        for fd in descriptors:
            os.close(fd)
        guard.close()
        os.close(wake)
        os.close(singleton)
        if activity is not None:
            activity.wait(timeout=7)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, TimeoutError):
        print('Wake-code settings were not confirmed. Check status through authenticated administration before retrying.', file=sys.stderr)
        raise SystemExit(1)
