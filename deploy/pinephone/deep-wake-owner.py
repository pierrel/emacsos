"""Privileged physical-input owner; graphical and app clients run as the UI user."""

import fcntl
import json
import math
import os
from pathlib import Path
import re
import runpy
import select
import shlex
import socket
import stat
import struct
import subprocess
import sys
import time


ROOT = Path('/usr/local/share/emacsos-openrc')
POWER = str(ROOT / 'session-power')
CALL = '/usr/local/sbin/emacsos-openrc-call'
EVENT = struct.Struct('@llHHi')
GRAB = 0x40044590
WAKEUP = 1 << 29


class RedPulse:
    """Borrow only an idle pattern LED; active warning policy keeps ownership."""
    PATTERN = '1 150 1 0 0 1 0 0'

    def __init__(self, state, schedule, led=Path('/sys/class/leds/red:indicator')):
        self.state, self.schedule, self.led = state, schedule, led
        self.record = state['DIRECTORY'] / 'led-pulse'
        self.restore()

    def selected(self):
        return '[pattern]' in (self.led / 'trigger').read_text().split()

    def start(self):
        try:
            if (not self.selected() or (self.led / 'max_brightness').read_text().strip() != '1'
                    or (self.led / 'pattern').read_text().strip()
                    or (self.led / 'brightness').read_text().strip() != '0'
                    or (self.led / 'repeat').read_text().strip() != '-1'):
                return False
            self.state['atomic_write'](self.record, {'idle_pattern': True})
            (self.led / 'repeat').write_text('1\n')
            (self.led / 'pattern').write_text(self.PATTERN + '\n')
            # The kernel performs the finite pulse even if this process dies.
            self.schedule(250, self.restore)
            return True
        except (OSError, ValueError):
            self.restore()
            return False

    def restore(self):
        try:
            if not self.record.exists():
                return False
            if self.state['private_read'](self.record) != {'idle_pattern': True}:
                return False
            pattern = (self.led / 'pattern').read_text().split()
            repeat = (self.led / 'repeat').read_text().strip()
            if self.selected() and pattern in ([], self.PATTERN.split()) and repeat in ('1', '-1'):
                # Cancel the timer synchronously before forcing off, then
                # restore the same idle trigger and repeat policy. Never erase
                # a different pattern installed by a newer warning owner.
                (self.led / 'pattern').write_text('\n')
                (self.led / 'brightness').write_text('0\n')
                (self.led / 'trigger').write_text('pattern\n')
                (self.led / 'repeat').write_text('-1\n')
            self.record.unlink(missing_ok=True)
        except (OSError, ValueError):
            pass
        return False


def snapshot():
    """Bounded trusted snapshot, without caller numbers or user content."""
    import dbus
    bus = dbus.SystemBus()
    owner = str(bus.get_name_owner('org.freedesktop.ModemManager1'))
    if not re.fullmatch(r':\d+\.\d+', owner):
        raise ValueError('invalid modem owner')
    objects = dbus.Interface(bus.get_object(owner, '/org/freedesktop/ModemManager1'),
                            'org.freedesktop.DBus.ObjectManager').GetManagedObjects(timeout=1)
    voice = 'org.freedesktop.ModemManager1.Modem.Voice'
    modems = [interfaces[voice] for interfaces in objects.values() if voice in interfaces]
    if len(modems) != 1 or len(modems[0].get('Calls', [])) > 16:
        raise ValueError('call inventory is unavailable or ambiguous')
    calls = []
    for path in modems[0].get('Calls', []):
        path = str(path)
        if not re.fullmatch(r'/org/freedesktop/ModemManager1/Call/[0-9]{1,20}', path):
            raise ValueError('invalid call identity')
        props = dbus.Interface(bus.get_object(owner, path),
                               'org.freedesktop.DBus.Properties').GetAll(
                                   'org.freedesktop.ModemManager1.Call', timeout=1)
        state, direction = int(props.get('State', 0)), int(props.get('Direction', 0))
        if direction == 1 and state in (3, 4):
            calls.append({'owner': owner, 'path': path, 'state': state})
    if str(bus.get_name_owner('org.freedesktop.ModemManager1')) != owner:
        raise ValueError('modem owner changed')
    print(json.dumps({'calls': calls}), flush=True)


def volume_device():
    found = []
    for name in Path('/sys/class/input').glob('event*/device/name'):
        if name.read_text().strip() == '1c21800.lradc':
            found.append(name.parents[1].name)
    if len(found) != 1:
        raise ValueError('physical volume input is absent or ambiguous')
    fd = os.open('/dev/input/' + found[0], os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        info = os.fstat(fd)
        parent = (Path('/sys/dev/char') / f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}'
                  / 'device/device').resolve()
        keys = int.from_bytes(fcntl.ioctl(fd, 0x80604521, bytes(96)), 'little')
        name = fcntl.ioctl(fd, 0x81004506, bytes(256)).split(b'\0', 1)[0]
        if (not stat.S_ISCHR(info.st_mode) or os.major(info.st_rdev) != 13
                or parent != Path('/sys/devices/platform/soc/1c21800.lradc')
                or (parent / 'driver').resolve().name != 'sun4i-a10-lradc-keys'
                or name != b'1c21800.lradc' or keys != (1 << 114 | 1 << 115)):
            raise ValueError('physical volume input binding does not match')
        fcntl.ioctl(fd, 0x400445a0, struct.pack('i', 1))
        return fd
    except BaseException:
        os.close(fd)
        raise


def read_packets(descriptors):
    """Drain a bounded available batch across all nonblocking input queues."""
    packets = []
    while True:
        received = False
        for fd in descriptors:
            try:
                data = os.read(fd, EVENT.size * 64)
            except BlockingIOError:
                continue
            if not data or len(data) % EVENT.size:
                raise ValueError('invalid physical input packet')
            received = True
            packets.extend((fd, event) for event in EVENT.iter_unpack(data))
            if len(packets) > 4096:
                raise ValueError('physical input batch overflowed')
        if not received:
            return sorted(packets, key=lambda packet: packet[1][:2])


class Owner:
    def __init__(self, guard, inputs, user, extra_events=None):
        import gi
        from gi.repository import Gio, GLib
        self.GLib, self.Gio = GLib, Gio
        self.guard, self.inputs, self.user = guard, inputs, user
        self.extra_events = extra_events or {}
        self.state = runpy.run_path(str(ROOT / 'deep-wake-state.py'))
        self.policy = runpy.run_path(str(ROOT / 'deep-wake-code.py'))
        self.state['initialize']()
        directory = self.state['DIRECTORY']
        self.singleton = os.open(directory / 'owner.lock', os.O_CREAT | os.O_RDWR
                                 | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        fcntl.flock(self.singleton, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM | socket.SOCK_NONBLOCK)
        (directory / 'control').unlink(missing_ok=True)
        self.server.bind(str(directory / 'control'))
        os.chmod(directory / 'control', 0o600)
        self.server.listen(4)
        self.config = self.state['configuration']()
        self.gate = self.policy['DeepWakeCode'](self.config['length'] if self.config else 1,
                      lambda entry: self.config is not None and self.state['verify'](entry, self.config),
                      self.display, self.red)
        self.client = None
        self.client_buffer = bytearray()
        self.client_locked = False
        self.preparing = False
        self.waiter = None
        self.writer = None
        self.writer_pid = None
        self.queued_input = []
        self.input_after_ns = 0
        self.peers = {}
        self.grabbed = False
        self.volume = None
        self.entry_guard = None
        self.generation = 0
        self.current_call = None
        self.screen = 'blank'
        self.dark = True
        self.pending_arm = None
        self.snapshot_busy = False
        self.call_epoch = 0
        self.snapshot_again = False
        self.snapshot_rearm = None
        self.operation_busy = False
        self.settings = None
        self.jobs = {}
        self.display_queue = []
        self.display_busy = False
        self.root = directory
        self.led = RedPulse(self.state, GLib.timeout_add)
        self.bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
        for interface, member in (('org.freedesktop.ModemManager1.Call', 'StateChanged'),
                                  ('org.freedesktop.ModemManager1.Modem.Voice', 'CallAdded'),
                                  ('org.freedesktop.ModemManager1.Modem.Voice', 'CallDeleted'),
                                  ('org.freedesktop.DBus', 'NameOwnerChanged')):
            daemon = interface == 'org.freedesktop.DBus'
            sender = 'org.freedesktop.DBus' if daemon else 'org.freedesktop.ModemManager1'
            arg0 = 'org.freedesktop.ModemManager1' if daemon else None
            self.bus.signal_subscribe(sender, interface, member, None, arg0,
                                      Gio.DBusSignalFlags.NONE, self.bus_changed)
        GLib.io_add_watch(self.server.fileno(), GLib.IO_IN, self.accept)
        GLib.io_add_watch(guard.fileno(), GLib.IO_IN, self.input_ready)
        self.timer = None
        self.stopping = False
        self.loop = GLib.MainLoop()
        self.ready_sent = False
        self.failed = False
        self.recovery_attempted = False

    def job(self, arguments, finish):
        if self.stopping:
            return
        process = self.Gio.Subprocess.new(['/usr/bin/timeout', '--foreground', '-s', 'TERM', '-k', '1', '35', *arguments],
                    self.Gio.SubprocessFlags.STDOUT_PIPE | self.Gio.SubprocessFlags.STDERR_SILENCE)
        self.jobs[id(process)] = process
        def done(child, result):
            self.jobs.pop(id(child), None)
            try:
                _, output, _ = child.communicate_utf8_finish(result)
                finish(child.get_successful(), output)
            except Exception:
                finish(False, '')
            if self.stopping and not self.jobs:
                self.loop.quit()
        process.communicate_utf8_async(None, None, done)

    def normal(self, action, finish=lambda *_: None):
        # Only fixed enum actions are admitted; neither UI data nor call strings
        # are interpolated into this shell command.
        if action not in ('press', 'wake', 'call-wake', 'call-blank', 'activity'):
            raise ValueError('invalid display action')
        token = self.generation if action == 'call-wake' else None
        if action in ('call-wake', 'wake'):
            self.dark = False
        self.display_queue.append((action, finish, token))
        self.next_display()

    def next_display(self):
        if self.display_busy:
            return
        if not self.display_queue:
            self.commit_settings()
            return
        action, callback, token = self.display_queue.pop(0)
        if token is not None and token != self.generation:
            self.next_display()
            return
        if action in ('call-wake', 'wake'):
            self.dark = False
        self.display_busy = True
        def finished(ok, _output):
            self.display_busy = False
            if ok and action == 'call-blank':
                self.dark = True
            callback(ok)
            self.next_display()
        # Root dispatcher supplies wake protection and performs the user-side
        # Sway transition. Do not run the compositor client as root.
        self.job(['/usr/local/sbin/emacsos-openrc-suspend', action], finished)

    def reply(self, peer, ok=True):
        if peer is None:
            return
        try:
            peer.sendall(json.dumps({'ok': ok}).encode() + b'\n')
        except OSError:
            pass
        self.close_peer(peer)

    def close_peer(self, peer):
        if self.waiter is peer:
            self.waiter = None
            self.resumed(self.gate.locked)
        entry = self.peers.pop(peer.fileno(), None)
        if entry:
            self.GLib.source_remove(entry['watch'])
        peer.close()

    def accept(self, *_):
        peer, _ = self.server.accept()
        uid = struct.unpack('3i', peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
        if uid != 0 or len(self.peers) >= 4:
            peer.close()
            return True
        peer.setblocking(False)
        watch = self.GLib.io_add_watch(peer.fileno(), self.GLib.IO_IN | self.GLib.IO_HUP,
                                      self.request, peer)
        self.peers[peer.fileno()] = {'socket': peer, 'buffer': bytearray(), 'watch': watch}
        self.GLib.timeout_add_seconds(130, self.peer_timeout, peer)
        return True

    def peer_timeout(self, peer):
        if peer.fileno() in self.peers:
            if self.settings and self.settings['peer'] is peer:
                self.end_settings(False)
            else:
                self.close_peer(peer)
        return False

    def request(self, _fd, _flags, peer):
        try:
            data = peer.recv(1025)
            if not data:
                if self.settings and self.settings['peer'] is peer:
                    self.end_settings(False)
                else:
                    self.close_peer(peer)
                return False
            entry = self.peers[peer.fileno()]
            entry['buffer'].extend(data)
            if len(entry['buffer']) > 1024:
                raise ValueError('oversized control request')
            if b'\n' not in entry['buffer']:
                return True
            message = json.loads(entry['buffer'])
            entry['buffer'].clear()
            operation = message.get('operation')
            if operation == 'prepare' and set(message) == {'operation'}:
                if self.settings or self.preparing or self.waiter or self.gate.deadline is not None:
                    raise ValueError('owner is busy')
                self.config = self.state['configuration']()
                if self.config is None:
                    raise ValueError('no code is configured')
                self.gate.length = self.config['length']
                self.preparing = True
                self.dark = True  # Native caller validated blank under its display lock.
                self.waiter = peer
                pid = struct.unpack('3i', peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]
                self.writer_pid = pid
                fd = os.pidfd_open(pid)
                watch = self.GLib.io_add_watch(fd, self.GLib.IO_IN, self.writer_gone)
                self.writer = (fd, watch)
                self.grab(True)
                self.start_client()
                if self.client_locked:
                    waiter = self.waiter
                    self.waiter = None
                    self.reply(waiter)
            elif operation == 'resume' and set(message) == {'operation', 'locked'} and type(message['locked']) is bool:
                if self.preparing:
                    pid = struct.unpack('3i', peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]
                    if pid != self.writer_pid:
                        raise ValueError('native writer identity changed')
                    self.resumed(message['locked'])
                self.reply(peer)
            elif operation in ('enroll', 'remove'):
                self.begin_settings(peer, message)
            elif operation in ('admin-disable', 'admin-change'):
                self.administration(peer, message)
            elif operation == 'status' and set(message) == {'operation'}:
                status = 'locked' if self.gate.locked else 'active' if self.config else 'disabled'
                peer.sendall(json.dumps({'ok': True, 'status': status}).encode() + b'\n')
                self.close_peer(peer)
            else:
                raise ValueError('invalid owner operation')
        except (OSError, ValueError, TypeError, KeyError):
            self.reply(peer, False)
            return False
        return peer.fileno() >= 0

    def resumed(self, locked):
        self.preparing = False
        self.writer_pid = None
        if self.writer:
            fd, watch = self.writer
            self.writer = None
            if watch is not None:
                self.GLib.source_remove(watch)
            os.close(fd)
        if locked:
            self.input_after_ns = self.state['input_boundary']()
            self.pending_arm = None
            self.gate.completed_sleep()
            self.refresh_calls()
        else:
            self.release_client()
        queued, self.queued_input = self.queued_input, []
        for fd, data in queued:
            self.button_packets(fd, data)
        self.gate.expire(time.monotonic())
        self.ready()

    def ready(self):
        if not self.ready_sent and not self.preparing and (not self.gate.locked or self.client_locked):
            print('ready', flush=True)
            self.ready_sent = True

    def writer_gone(self, *_):
        if not self.preparing:
            return False
        self.writer = (self.writer[0], None)
        def finished(ok, output):
            if self.preparing:
                if ok:
                    try:
                        self.resumed(json.loads(output)['locked'])
                        return
                    except (ValueError, KeyError, TypeError):
                        pass
                self.failed = True
                self.shutdown()
        self.job(['/usr/bin/python3', '-I', str(ROOT / 'deep-wake-owner.py'), 'reconcile'], finished)
        return False

    def start_client(self):
        if self.client and self.client.poll() is None:
            return
        self.client_locked = False
        self.client_buffer.clear()
        runtime = Path('/run/emacsos-ui')
        info = runtime.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != self.user.pw_uid
                or stat.S_IMODE(info.st_mode) != 0o700):
            raise ValueError('unsafe graphical runtime')
        wayland = [path for path in runtime.glob('wayland-*') if stat.S_ISSOCK(path.lstat().st_mode)]
        if (len(wayland) != 1 or wayland[0].lstat().st_uid != self.user.pw_uid
                or not re.fullmatch(r'wayland-[0-9]+', wayland[0].name)):
            raise ValueError('trusted graphical socket is unavailable or ambiguous')
        command = ['/usr/bin/env', '-i', 'HOME=' + self.user.pw_dir,
                   'USER=' + self.user.pw_name, 'LOGNAME=' + self.user.pw_name,
                   'PATH=/usr/bin:/usr/sbin:/bin:/sbin', 'XDG_RUNTIME_DIR=' + str(runtime),
                   'WAYLAND_DISPLAY=' + wayland[0].name, 'GDK_BACKEND=wayland',
                   '/usr/bin/python3', '-I', str(ROOT / 'phone-lock-screen.py')]
        self.client = subprocess.Popen(['/bin/su', '-s', '/bin/sh', self.user.pw_name, '-c',
                            'exec ' + shlex.join(command)],
                           stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, close_fds=True, bufsize=0)
        os.set_blocking(self.client.stdout.fileno(), False)
        os.set_blocking(self.client.stdin.fileno(), False)
        self.GLib.io_add_watch(self.client.stdout.fileno(), self.GLib.IO_IN | self.GLib.IO_HUP,
                              self.client_events, self.client)

    def client_events(self, fd, _flags, process):
        if process is not self.client:
            return False
        try:
            data = os.read(fd, 4096)
            if not data:
                self.client_died(process)
                return False
            self.client_buffer.extend(data)
            while b'\n' in self.client_buffer:
                line, _, rest = self.client_buffer.partition(b'\n')
                self.client_buffer[:] = rest
                if len(line) > 1024:
                    raise ValueError('oversized lock event')
                event = json.loads(line)
                if event.get('event') == 'locked':
                    self.client_locked = True
                    self.recovery_attempted = False
                    if self.waiter:
                        waiter = self.waiter
                        self.waiter = None
                        self.reply(waiter)
                    if self.gate.locked:
                        self.show_call()
                    elif not self.preparing:
                        self.release_client()
                    self.ready()
                elif event.get('event') == 'action':
                    self.call_action(event)
                elif event.get('event') == 'released':
                    self.client_locked = False
            if len(self.client_buffer) > 1024:
                raise ValueError('oversized lock event')
        except (OSError, ValueError, TypeError):
            process.kill()
            self.client_died(process)
            return False
        return True

    def client_died(self, process):
        process.wait(timeout=2)
        self.client = None
        self.client_locked = False
        if self.waiter is not None:
            # No writer can proceed before acquisition is acknowledged. A
            # failed acquisition is a veto, not a reason to lock or retry.
            self.reply(self.waiter, False)
            return
        if not self.stopping and (self.gate.locked or self.preparing):
            # Sway's abandoned-lock red fallback contains no app content. Blank
            # before reacquisition; never treat client death as authentication.
            retry = not self.recovery_attempted
            self.recovery_attempted = True
            self.normal('call-blank', lambda ok: self.start_client() if ok and retry else None)

    def client_command(self, screen):
        if not self.client or not self.client_locked:
            raise ValueError('compositor lock is not acknowledged')
        value = {'screen': screen}
        if screen != 'release':
            value['generation'] = self.generation
        data = json.dumps(value).encode() + b'\n'
        try:
            if os.write(self.client.stdin.fileno(), data) != len(data):
                raise ValueError('short lock control write')
        except (BlockingIOError, BrokenPipeError):
            self.client.kill()
            raise ValueError('lock client is not accepting control') from None

    def release_client(self):
        try:
            if self.client_locked:
                self.client_command('release')
        except (OSError, ValueError):
            # Failed release can leave Sway's abandoned lock even after veto.
            # Fail this owner into existing session supervision for recovery.
            self.failed = True
            self.shutdown()
        finally:
            # A live process with release queued is no longer proof that
            # a new native writer has an acquired compositor lock.
            self.client_locked = False
            self.grab(False)
            self.current_call = None
            self.screen = 'blank'
            self.generation += 1
            self.call_epoch += 1
            self.snapshot_busy = False
            self.snapshot_again = False
            self.snapshot_rearm = None

    def grab(self, enabled):
        if enabled == self.grabbed:
            return
        if self.volume is None:
            self.volume = volume_device()
            self.inputs[self.volume] = ('volume', 0)
            self.guard.register(self.volume, select.EPOLLIN | WAKEUP)
        for fd, (name, _key) in self.inputs.items():
            if name in ('axp20x-pek', 'volume'):
                fcntl.ioctl(fd, GRAB, int(enabled))
        self.grabbed = enabled

    def display(self, action):
        if action == 'press':
            self.normal('press')
        elif action == 'wake':
            self.normal('wake')
        elif action == 'entry':
            previous = self.screen
            self.screen = 'blank'
            self.generation += 1
            if previous != 'blank':
                self.normal('call-blank')
            if self.client_locked:
                self.client_command('blank')
            elif self.client is None:
                # One new deliberate physical attempt may request recovery;
                # there is no automatic failure/reacquisition loop.
                self.start_client()
            self.keep_awake(True)
            self.schedule_expiry()
            # Captured physical buttons no longer reach the Sway seat. Re-arm
            # its existing idle policy with the already-consumed activity key,
            # without lighting output or leaking the code to ordinary clients.
            self.normal('activity')
        elif action == 'unlock':
            (self.root / 'state').unlink()
            self.release_client()
            self.keep_awake(False)
            self.normal('wake')

    def keep_awake(self, enabled):
        if enabled and self.entry_guard is None:
            event = os.eventfd(1, os.EFD_CLOEXEC)
            guard = select.epoll()
            guard.register(event, select.EPOLLIN | WAKEUP)
            self.entry_guard = (guard, event)
        elif not enabled and self.entry_guard:
            guard, event = self.entry_guard
            guard.close()
            os.close(event)
            self.entry_guard = None

    def schedule_expiry(self):
        if self.timer is not None:
            self.GLib.source_remove(self.timer)
        remaining = max(0, self.gate.deadline - time.monotonic())
        self.timer = self.GLib.timeout_add(max(1, math.ceil(remaining * 1000)), self.expire)

    def expire(self):
        self.timer = None
        now = time.monotonic()
        if self.gate.deadline is not None and now < self.gate.deadline:
            self.schedule_expiry()
            return False
        self.gate.expire(now)
        if self.settings is None:
            self.keep_awake(False)
        return False

    def red(self):
        self.keep_awake(False)
        self.led.start()
        self.normal('call-blank')

    def input_ready(self, *_):
        try:
            return self.read_input()
        except (OSError, ValueError, RuntimeError):
            self.failed = True
            return self.shutdown()

    def read_input(self):
        ready = self.guard.poll(0, 16)
        for fd, flags in ready:
            if fd not in self.inputs:
                if fd not in self.extra_events:
                    raise ValueError('unhandled configured monitor source')
                self.extra_events[fd](flags)
            elif flags & (select.EPOLLERR | select.EPOLLHUP):
                raise RuntimeError('trusted physical input disappeared')
        # Power and volume use distinct kernel queues. Merge by the common
        # monotonic timestamp before interpreting a burst, rather than making
        # epoll descriptor order part of the code.
        packets = read_packets(tuple(self.inputs))
        wake_requested = False
        for fd, event in packets:
            name, key = self.inputs[fd]
            data = EVENT.pack(*event)
            if name == 'gpio-keys':
                if any(kind == 0 and code == 3 or kind == 1 and code == key and value == 1
                       for _, _, kind, code, value in (event,)):
                    if self.gate.locked:
                        self.refresh_calls()
                    elif not self.preparing:
                        wake_requested = True
            elif self.settings:
                self.settings_input(data)
            elif self.preparing:
                if sum(len(packet) for _, packet in self.queued_input) + len(data) > EVENT.size * 128:
                    raise ValueError('physical input queue overflowed during native sleep')
                self.queued_input.append((fd, data))
            else:
                self.button_packets(fd, data)
        if wake_requested:
            self.normal('wake')
        return True

    def button_packets(self, fd, data):
        for sec, usec, kind, code, value in EVENT.iter_unpack(data):
            if self.gate.locked and sec * 1_000_000_000 + usec * 1000 <= self.input_after_ns:
                continue
            if self.pending_arm is not None:
                continue
            if (self.gate.locked and self.gate.deadline is None and not self.dark
                    and kind == 1 and code == 116 and value == 1):
                # A call can have illuminated the restricted surface. Establish
                # actual output-off before opening any silent entry window.
                self.generation += 1
                token = self.generation
                self.pending_arm = token
                self.screen = 'blank'
                if self.client_locked:
                    self.client_command('blank')
                armed_at = sec + usec / 1_000_000
                def blanked(ok, fd=fd, token=token, armed_at=armed_at):
                    if self.pending_arm != token or token != self.generation:
                        return
                    self.pending_arm = None
                    if not ok:
                        self.red()
                        return
                    self.gate.packets(EVENT.pack(0, 0, 1, 116, 1), armed_at, fd)
                    keys = int.from_bytes(fcntl.ioctl(fd, 0x80604518, bytes(96)), 'little')
                    if not keys & 1 << 116:
                        self.gate.packets(EVENT.pack(0, 0, 1, 116, 0), armed_at, fd)
                    self.gate.expire(time.monotonic())
                self.normal('call-blank', blanked)
                continue
            self.gate.packets(EVENT.pack(sec, usec, kind, code, value), sec + usec / 1_000_000, fd)

    def bus_changed(self, _bus, _sender, _path, interface, _member, parameters):
        if interface == 'org.freedesktop.DBus' and parameters.unpack()[0] != 'org.freedesktop.ModemManager1':
            return
        if self.settings:
            self.end_settings(False)
        if self.gate.locked:
            self.refresh_calls()

    def refresh_calls(self, rearm=None):
        if self.snapshot_busy:
            self.snapshot_again = True
            if rearm is not None:
                self.snapshot_rearm = rearm
            return
        self.snapshot_busy = True
        epoch = self.call_epoch
        def finished(ok, output):
            if epoch != self.call_epoch:
                return
            self.snapshot_busy = False
            if self.gate.locked:
                previous = self.current_call
                try:
                    calls = json.loads(output)['calls'] if ok else []
                    if len(calls) > 1:
                        calls = []
                    self.current_call = calls[0] if calls else None
                except (ValueError, KeyError, TypeError):
                    self.current_call = None
                # Retry controls only on the action's original surface. A
                # delayed action snapshot cannot replace a newer dark entry.
                if previous != self.current_call or rearm == self.generation:
                    self.show_call()
            if self.snapshot_again:
                self.snapshot_again = False
                rearm_next = self.snapshot_rearm
                self.snapshot_rearm = None
                self.refresh_calls(rearm=rearm_next)
        self.job(['/usr/bin/python3', '-I', str(ROOT / 'deep-wake-owner.py'), 'snapshot'], finished)

    def show_call(self):
        if not self.client_locked:
            return
        self.gate.cancel_entry()
        self.pending_arm = None
        self.keep_awake(False)
        self.generation += 1
        screen = ('incoming' if self.current_call['state'] == 3 else 'active') if self.current_call else 'blank'
        self.screen = screen
        if screen == 'blank':
            token = self.generation
            self.normal('call-blank', lambda ok: self.client_command('blank')
                        if ok and self.client_locked and token == self.generation else None)
        else:
            self.client_command(screen)
            self.normal('call-wake')

    def call_action(self, event):
        call = self.current_call
        action = event.get('action')
        if (not self.gate.locked or not call
                or type(event.get('generation')) is not int
                or event.get('generation') != self.generation
                or action not in (('answer', 'decline') if call['state'] == 3 else ('hangup',))):
            return
        if self.operation_busy:
            # A newer active-call surface may be tapped before Answer finishes.
            # Clear its local pending state without replaying an old action.
            self.client_command(self.screen)
            return
        self.operation_busy = True
        generation = self.generation
        def finished(_ok, _output):
            self.operation_busy = False
            self.refresh_calls(rearm=generation)
        self.job([CALL, 'answer' if action == 'answer' else 'hangup', call['owner'], call['path']], finished)

    def begin_settings(self, peer, message):
        admin = message.get('operation') == 'admin-change'
        if (self.settings or self.preparing or (self.gate.locked and not admin)
                or set(message) != {'operation', 'length'}):
            raise ValueError('unlock before changing wake-code settings')
        length = message['length']
        def progress(text):
            peer.sendall(json.dumps({'progress': text}).encode() + b'\n')
            if not self.gate.locked and not self.display_busy:
                self.normal('activity')
        def complete(sequence):
            request = self.settings
            if request is None or request['entry'] is not entry:
                return
            def save():
                if self.settings is not request:
                    return
                monitor = runpy.run_path(str(ROOT / 'power-monitor'))
                held = monitor['locked_file']('/run/emacsos-power-state.lock', self.user.pw_uid)
                try:
                    if self.gate.locked and not admin:
                        raise ValueError('phone became locked during setup')
                    if sequence is None:
                        self.state['CONFIG'].unlink(missing_ok=True)
                        self.config = None
                    else:
                        self.state['enroll'](sequence)
                        self.config = self.state['configuration']()
                        self.gate.length = self.config['length']
                finally:
                    os.close(held)
                self.end_settings(True)
            request['commit'] = save
            self.commit_settings()
        self.grab(True)
        buttons = set()
        for fd, (name, _) in self.inputs.items():
            if name in ('axp20x-pek', 'volume'):
                keys = int.from_bytes(fcntl.ioctl(fd, 0x80604518, bytes(96)), 'little')
                buttons.update(key for key in (114, 115, 116) if keys & 1 << key)
        try:
            entry = self.policy['Enrollment'](length, message['operation'] == 'remove',
                                              time.monotonic(), progress, complete)
        except (OSError, ValueError):
            if not self.gate.locked:
                self.grab(False)
            raise
        entry.buttons.update(buttons)
        self.settings = {'peer': peer, 'entry': entry}
        self.keep_awake(True)
        def tick():
            if self.settings is None:
                return False
            try:
                if 'commit' not in self.settings:
                    self.settings['entry'].tick(time.monotonic())
            except (OSError, ValueError, TimeoutError):
                self.end_settings(False)
                return False
            return True
        self.GLib.timeout_add(100, tick)

    def commit_settings(self):
        if self.stopping or self.settings is None or self.display_busy or self.display_queue:
            return
        commit = self.settings.pop('commit', None)
        if commit is not None:
            try:
                commit()
            except (OSError, ValueError, TimeoutError):
                self.end_settings(False)

    def settings_input(self, data):
        if 'commit' in self.settings:
            return
        try:
            for sec, usec, kind, code, value in EVENT.iter_unpack(data):
                self.settings['entry'].packets(EVENT.pack(sec, usec, kind, code, value),
                                               sec + usec / 1_000_000)
        except (OSError, ValueError, TimeoutError):
            self.end_settings(False)

    def end_settings(self, ok):
        if self.settings is None:
            return
        peer = self.settings['peer']
        self.settings = None
        self.keep_awake(False)
        if not self.gate.locked:
            self.grab(False)
        self.reply(peer, ok)

    def administration(self, peer, message):
        if message['operation'] == 'admin-change':
            self.begin_settings(peer, message)
            return
        if set(message) != {'operation'} or self.preparing or self.settings:
            raise ValueError('owner is busy')
        monitor = runpy.run_path(str(ROOT / 'power-monitor'))
        held = monitor['locked_file']('/run/emacsos-power-state.lock', self.user.pw_uid)
        try:
            self.state['CONFIG'].unlink(missing_ok=True)
            (self.root / 'state').unlink(missing_ok=True)
            self.config = None
            self.gate.cancel_entry()
            self.gate.locked = False
        finally:
            os.close(held)
        self.keep_awake(False)
        self.release_client()
        self.normal('wake', lambda ok: self.reply(peer, ok))

    def shutdown(self, *_):
        self.stopping = True
        self.display_queue.clear()
        self.keep_awake(False)
        self.led.restore()
        if self.client:
            self.client.stdin.close()
        # Drain bounded in-flight helpers before the signalable parent exits;
        # ending the owner must not leave privileged effects across a respawn.
        if not self.jobs:
            self.loop.quit()
        return False

    def run(self, lifeline):
        self.GLib.io_add_watch(lifeline, self.GLib.IO_IN | self.GLib.IO_HUP, self.shutdown)
        if (self.root / 'state').exists():
            self.preparing = True
            self.grab(True)
            self.start_client()
            def recovered(ok, output):
                if ok:
                    try:
                        self.resumed(json.loads(output)['locked'])
                        return
                    except (ValueError, KeyError, TypeError):
                        pass
                self.failed = True
                self.shutdown()
            self.job(['/usr/bin/python3', '-I', str(ROOT / 'deep-wake-owner.py'), 'reconcile'], recovered)
        else:
            self.ready()
        self.loop.run()
        if self.client:
            self.client.wait(timeout=3)
        os.close(lifeline)
        if self.failed:
            raise RuntimeError('trusted wake owner stopped')


if __name__ == '__main__':
    if os.geteuid() != 0 or sys.argv[1:] not in (['snapshot'], ['reconcile']):
        raise SystemExit('fixed root owner entry is required')
    try:
        if sys.argv[1] == 'snapshot':
            snapshot()
        else:
            monitor = runpy.run_path(str(ROOT / 'power-monitor'))
            state = runpy.run_path(str(ROOT / 'deep-wake-state.py'))
            user = __import__('pwd').getpwnam('emacsos-lab')
            fd = monitor['locked_file']('/run/emacsos-power-state.lock', user.pw_uid, blocking=True)
            try:
                print(json.dumps({'locked': state['resolve']()}), flush=True)
            finally:
                os.close(fd)
    except Exception:
        raise SystemExit(1)
