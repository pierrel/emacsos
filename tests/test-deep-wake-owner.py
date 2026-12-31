"""Owner trust/liveness regressions without GUI, a modem or privileged devices."""

import importlib.util
import os
import json
import stat
from pathlib import Path
from types import SimpleNamespace
import unittest
import tempfile
import select
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[1] / 'deploy/pinephone/deep-wake-owner.py'
spec = importlib.util.spec_from_file_location('deep_wake_owner', SOURCE)
owner_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(owner_module)


class CallFencing(unittest.TestCase):
    def setUp(self):
        self.owner = owner_module.Owner.__new__(owner_module.Owner)
        self.owner.gate = SimpleNamespace(locked=True)
        self.owner.current_call = {'state': 3, 'owner': ':1.42',
                                  'path': '/org/freedesktop/ModemManager1/Call/17'}
        self.owner.generation = 7
        self.owner.operation_busy = False
        self.jobs = []
        self.owner.job = lambda args, finish: self.jobs.append((args, finish))

    def test_only_current_restricted_incoming_action_reaches_exact_call(self):
        self.owner.call_action({'generation': 7, 'action': 'answer'})
        self.assertEqual(self.jobs[0][0], [owner_module.CALL, 'answer', ':1.42',
                                         '/org/freedesktop/ModemManager1/Call/17'])
        self.assertTrue(self.owner.operation_busy)

    def test_late_action_unlocked_state_and_wrong_action_never_mutate_a_call(self):
        for event in ({'generation': 6, 'action': 'answer'},
                      {'generation': True, 'action': 'answer'},
                      {'generation': 7, 'action': 'dial'},
                      {'generation': 7, 'action': 'hangup'}):
            self.owner.call_action(event)
        self.assertEqual(self.jobs, [])
        self.owner.gate.locked = False
        self.owner.call_action({'generation': 7, 'action': 'answer'})
        self.assertEqual(self.jobs, [])

    def test_active_call_only_allows_exact_hangup_and_completion_never_unlocks(self):
        self.owner.current_call['state'] = 4
        self.owner.call_action({'generation': 7, 'action': 'answer'})
        self.assertEqual(self.jobs, [])
        self.owner.call_action({'generation': 7, 'action': 'hangup'})
        self.assertEqual(self.jobs[0][0][1], 'hangup')
        refreshed = []
        self.owner.refresh_calls = lambda **values: refreshed.append(values)
        self.owner.generation = 8
        self.jobs[0][1](True, '')
        self.assertEqual(refreshed, [{'rearm': 7}])
        self.assertTrue(self.owner.gate.locked)

    def test_active_surface_busy_rejection_restores_controls_before_answer_finishes(self):
        self.owner.call_action({'generation': 7, 'action': 'answer'})
        self.owner.current_call['state'] = 4
        self.owner.generation = 8
        self.owner.screen = 'active'
        commands, refreshed = [], []
        self.owner.client_command = commands.append
        self.owner.refresh_calls = lambda **values: refreshed.append(values)
        self.owner.call_action({'generation': 8, 'action': 'hangup'})
        self.assertEqual(len(self.jobs), 1)
        self.assertEqual(commands, ['active'])
        self.jobs[0][1](True, '')
        self.assertEqual(refreshed, [{'rearm': 7}])


class ClientLiveness(unittest.TestCase):
    def test_broken_release_enters_supervised_failure_and_releases_input(self):
        read_fd, write_fd = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
        os.close(read_fd)
        self.addCleanup(os.close, write_fd)
        owner = owner_module.Owner.__new__(owner_module.Owner)
        owner.client_locked = True
        owner.generation = owner.call_epoch = 0
        owner.failed = False
        effects = []
        owner.client = SimpleNamespace(stdin=SimpleNamespace(fileno=lambda: write_fd),
                                       kill=lambda: effects.append('killed'))
        owner.shutdown = lambda: effects.append('shutdown')
        owner.grab = lambda enabled: effects.append(('grab', enabled))
        owner.release_client()
        self.assertTrue(owner.failed)
        self.assertFalse(owner.client_locked)
        self.assertEqual(effects, ['killed', 'shutdown', ('grab', False)])

    def test_release_then_new_prepare_never_acknowledges_releasing_client(self):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        process = SimpleNamespace(poll=lambda: None, wait=lambda **_: None)
        owner.client, owner.client_locked = process, True
        owner.generation = owner.call_epoch = 0
        commands, replies = [], []
        owner.client_command = commands.append
        owner.grab = lambda _: None
        owner.release_client()
        self.assertEqual(commands, ['release'])
        self.assertFalse(owner.client_locked)
        peer = SimpleNamespace(recv=lambda _: b'{"operation":"prepare"}\n',
            fileno=lambda: 5, getsockopt=lambda *_: owner_module.struct.pack('3i', 321, 0, 0))
        owner.peers = {5: {'buffer': bytearray()}}
        owner.settings = None
        owner.preparing = False
        owner.waiter = None
        owner.gate = SimpleNamespace(deadline=None)
        owner.state = {'configuration': lambda: {'length': 3}}
        owner.GLib = SimpleNamespace(IO_IN=1, io_add_watch=lambda *_: 7)
        owner.reply = lambda _peer, ok=True: replies.append(ok)
        with patch.object(owner_module.os, 'pidfd_open', return_value=9):
            owner.request(5, 1, peer)
        self.assertEqual(replies, [])
        self.assertIs(owner.waiter, peer)
        owner.client_died(process)
        self.assertEqual(replies, [False])

    def test_stopped_client_cannot_block_private_pipe_or_lifeline_handling(self):
        read_fd, write_fd = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
        self.addCleanup(os.close, read_fd)
        self.addCleanup(os.close, write_fd)
        while True:
            try:
                os.write(write_fd, b'x' * 4096)
            except BlockingIOError:
                break
        killed = []
        owner = owner_module.Owner.__new__(owner_module.Owner)
        owner.client_locked = True
        owner.generation = 1
        owner.client = SimpleNamespace(stdin=SimpleNamespace(fileno=lambda: write_fd),
                                       kill=lambda: killed.append(True))
        with self.assertRaises(ValueError):
            owner.client_command('blank')
        self.assertEqual(killed, [True])


class CallTransitions(unittest.TestCase):
    def test_release_resets_call_and_old_snapshot_cannot_change_new_session(self):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        owner.gate = SimpleNamespace(locked=True)
        owner.client_locked = True
        owner.client_command = lambda _: None
        owner.grab = lambda _: None
        owner.generation = 7
        owner.call_epoch = 0
        owner.current_call = {'state': 4}
        owner.screen = 'active'
        owner.snapshot_busy = owner.snapshot_again = False
        owner.snapshot_rearm = None
        jobs, screens = [], []
        owner.job = lambda args, finish: jobs.append(finish)
        owner.show_call = lambda: screens.append('changed')
        owner.refresh_calls()
        owner.release_client()
        self.assertIsNone(owner.current_call)
        self.assertEqual(owner.screen, 'blank')
        owner.client_locked = True
        owner.refresh_calls()
        jobs[0](True, json.dumps({'calls': [{'state': 4}]}))
        self.assertTrue(owner.snapshot_busy)
        self.assertIsNone(owner.current_call)
        jobs[1](True, json.dumps({'calls': []}))
        self.assertFalse(owner.snapshot_busy)
        self.assertEqual(screens, [])

    def test_late_blank_completion_cannot_erase_successor_call_controls(self):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        owner.client_locked = True
        owner.gate = SimpleNamespace(cancel_entry=lambda: None)
        owner.keep_awake = lambda _: None
        owner.pending_arm = None
        owner.generation = 7
        owner.call_epoch = 0
        owner.current_call = None
        commands, jobs = [], []
        owner.client_command = commands.append
        owner.normal = lambda action, finish=lambda *_: None: jobs.append((action, finish))
        owner.show_call()
        old_blank = jobs[0][1]
        owner.current_call = {'state': 3}
        owner.show_call()
        self.assertEqual(commands, ['incoming'])
        old_blank(True)
        self.assertEqual(commands, ['incoming'])

    def test_action_refresh_rearms_unchanged_call_after_fresh_snapshot(self):
        self.action_refresh(False)

    def test_delayed_action_snapshot_cannot_replace_successor_dark_entry(self):
        self.action_refresh(True)

    def action_refresh(self, successor_entry):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        owner.gate = SimpleNamespace(locked=True)
        owner.generation = 7
        owner.call_epoch = 0
        owner.current_call = {'state': 3, 'owner': ':1.42', 'path': '/org/freedesktop/ModemManager1/Call/17'}
        owner.snapshot_busy = False
        owner.snapshot_again = False
        owner.snapshot_rearm = None
        jobs, screens = [], []
        owner.job = lambda args, finish: jobs.append(finish)
        owner.show_call = lambda: screens.append('shown')
        reply = json.dumps({'calls': [owner.current_call]})
        owner.refresh_calls()  # Background read began before action completion.
        owner.refresh_calls(rearm=7)
        jobs[0](True, reply)
        self.assertEqual(screens, [])
        self.assertEqual(len(jobs), 2)
        if successor_entry:
            owner.generation = 8
        jobs[1](True, reply)
        self.assertEqual(screens, [] if successor_entry else ['shown'])


class ExpiryAndRecovery(unittest.TestCase):
    def gate(self, owner, effects):
        owner.input_after_ns = 0
        policy = __import__('runpy').run_path(str(SOURCE.with_name('deep-wake-code.py')))
        owner.gate = policy['DeepWakeCode'](1, lambda _: True, effects.append,
                                           lambda: effects.append('red'))
        owner.gate.completed_sleep()

    def test_early_timer_keeps_guard_and_reschedules_until_actual_deadline(self):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        effects, timers, guards = [], [], []
        self.gate(owner, effects)
        owner.gate.deadline = 10
        owner.timer = 7
        owner.settings = None
        owner.GLib = SimpleNamespace(source_remove=lambda _: None,
            timeout_add=lambda delay, fn: timers.append((delay, fn)) or 8)
        owner.keep_awake = guards.append
        with patch.object(owner_module.time, 'monotonic', return_value=9.9995):
            owner.expire()
        self.assertEqual(owner.gate.deadline, 10)
        self.assertEqual(timers[0][0], 1)
        self.assertEqual(guards, [])
        with patch.object(owner_module.time, 'monotonic', return_value=10.001):
            timers[0][1]()
        self.assertIsNone(owner.gate.deadline)
        self.assertEqual(effects, ['red'])
        self.assertEqual(guards, [False])

    def test_slow_blank_cannot_restart_five_seconds_from_completion(self):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        effects, transitions = [], []
        self.gate(owner, effects)
        owner.dark = False
        owner.pending_arm = None
        owner.generation = 1
        owner.client_locked = True
        owner.client_command = lambda _: None
        owner.normal = lambda action, finish=lambda *_: None: transitions.append(finish)
        owner.red = lambda: effects.append('red')
        owner.button_packets(3, owner_module.EVENT.pack(10, 0, 1, 116, 1))
        with patch.object(owner_module.time, 'monotonic', return_value=15.1), \
             patch.object(owner_module.fcntl, 'ioctl', return_value=bytes(96)):
            transitions[0](True)
        self.assertTrue(owner.gate.locked)
        self.assertIsNone(owner.gate.deadline)
        self.assertEqual(effects, ['entry', 'red'])
        self.assertEqual(owner.gate.buttons, set())

    def test_failed_writer_reconcile_exits_instead_of_staying_preparing(self):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        owner.preparing = True
        owner.writer = (3, 4)
        owner.failed = False
        jobs, stopped = [], []
        owner.job = lambda args, finish: jobs.append(finish)
        owner.shutdown = lambda: stopped.append(True)
        owner.writer_gone()
        jobs[0](False, '')
        self.assertTrue(owner.failed)
        self.assertEqual(stopped, [True])

    def test_native_cutoff_discards_pre_entry_input_and_keeps_real_wake_and_symbols(self):
        for queued_wake in (False, True):
            with self.subTest(queued_wake=queued_wake):
                owner = owner_module.Owner.__new__(owner_module.Owner)
                effects = []
                self.gate(owner, effects)
                now = owner_module.time.monotonic()
                cutoff = int((now - 1) * 1_000_000_000)
                owner.state = {'input_boundary': lambda: cutoff}
                owner.gate.buttons.add(116)
                owner.gate.resync.add(3)
                owner.preparing = True
                owner.writer = None
                owner.pending_arm = 99
                owner.dark = True
                owner.refresh_calls = lambda: None
                owner.ready = lambda: None
                def sequence(start):
                    packets = []
                    for offset, value in ((0, 1), (.1, 0), (.2, 1), (.3, 0)):
                        stamp = start + offset
                        sec = int(stamp)
                        packets.append(owner_module.EVENT.pack(sec, int((stamp-sec)*1e6), 1, 116, value))
                    return b''.join(packets)
                old = sequence(now - 2)
                fresh = sequence(now - .5)
                owner.queued_input = [(3, old)] + ([(3, fresh)] if queued_wake else [])
                owner.resumed(True)
                if not queued_wake:
                    self.assertTrue(owner.gate.locked)
                    self.assertIsNone(owner.gate.deadline)
                    self.assertEqual(owner.gate.buttons, set())
                    owner.button_packets(3, old)  # Old packets can also be drained after resume.
                    self.assertEqual(effects, [])
                    owner.button_packets(3, fresh)
                self.assertEqual(effects, ['entry', 'unlock'])
                self.assertFalse(owner.gate.locked)


class SettingsCommit(unittest.TestCase):
    def test_activity_completion_serializes_save_and_cancel_invalidates_it(self):
        from unittest.mock import Mock
        policy = __import__('runpy').run_path(str(SOURCE.with_name('deep-wake-code.py')))
        for canceled, locked, stopping in ((False, False, False), (True, False, False),
                                          (False, True, False), (False, False, True)):
            with self.subTest(canceled=canceled, locked=locked, stopping=stopping):
                owner = owner_module.Owner.__new__(owner_module.Owner)
                owner.settings = None
                owner.stopping = False
                owner.preparing = False
                owner.gate = SimpleNamespace(locked=False)
                owner.policy = policy
                owner.inputs = {}
                owner.user = SimpleNamespace(pw_uid=os.getuid())
                config = Mock()
                owner.state = {'CONFIG': config}
                owner.grab = owner.keep_awake = lambda _: None
                owner.generation = 0
                owner.display_queue = []
                owner.display_busy = False
                owner.GLib = SimpleNamespace(timeout_add=lambda *_: 7)
                jobs, replies, locks = [], [], []
                owner.job = lambda args, finish: jobs.append(finish)
                owner.reply = lambda _peer, ok: replies.append(ok)
                peer = SimpleNamespace(sendall=lambda _: None)
                owner.begin_settings(peer, {'operation': 'remove', 'length': 1})
                owner.settings['entry'].complete(None)
                self.assertTrue(owner.display_busy)
                config.unlink.assert_not_called()
                if canceled:
                    owner.end_settings(False)
                owner.gate.locked = locked
                owner.stopping = stopping
                def acquire(*_):
                    locks.append('acquired')
                    return os.open(os.devnull, os.O_RDONLY)
                with patch.object(owner_module.runpy, 'run_path', return_value={'locked_file': acquire}):
                    jobs[0](True, '')
                self.assertEqual(replies, [] if stopping else [not (canceled or locked)])
                self.assertEqual(config.unlink.call_count, int(not (canceled or locked or stopping)))
                self.assertEqual(len(locks), int(not (canceled or stopping)))


class SettingsRecovery(unittest.TestCase):
    def test_refused_socket_routes_setup_to_guarded_standalone_capture(self):
        path = SOURCE.with_name('deep-wake-settings.py')
        spec = importlib.util.spec_from_file_location('deep_wake_settings', path)
        settings = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(settings)
        from unittest.mock import MagicMock
        directory = MagicMock()
        control = directory.__truediv__.return_value
        control.exists.return_value = True
        control.lstat.return_value = SimpleNamespace(st_mode=stat.S_IFSOCK | 0o600, st_uid=0)
        state = {'initialize': lambda: None, 'DIRECTORY': directory}
        for operation in ('settings', 'admin-change'):
            with self.subTest(operation=operation), \
                 patch.object(settings.os, 'geteuid', return_value=0), \
                 patch.object(settings.sys, 'argv', ['settings.py', operation]), \
                 patch.object(settings.runpy, 'run_path', return_value=state), \
                 patch.object(settings.select, 'select', return_value=([0], [], [])), \
                 patch.object(settings.os, 'read', return_value=b'{"operation":"enroll","length":3}\n'), \
                 patch.object(settings.socket, 'socket') as socket_factory, \
                 patch.object(settings, 'standalone') as capture:
                socket_factory.return_value.__enter__.return_value.connect.side_effect = ConnectionRefusedError()
                settings.main()
                capture.assert_called_once_with(state, {'operation': 'enroll' if operation == 'settings'
                                                        else 'admin-change', 'length': 3})
        marker = directory.__truediv__.return_value
        marker.exists.return_value = True
        with self.assertRaisesRegex(ValueError, 'unlock before changing'), \
             patch.object(settings.runpy, 'run_path', side_effect=AssertionError('locked setup reached imports')):
            settings.standalone(state, {'operation': 'enroll', 'length': 3})


class DeviceBurst(unittest.TestCase):
    def test_known_charging_error_source_reaches_its_rebaseline_handler(self):
        owner = owner_module.Owner.__new__(owner_module.Owner)
        owner.guard = SimpleNamespace(poll=lambda *_: [(8, select.EPOLLERR)])
        owner.inputs = {}
        received = []
        owner.extra_events = {8: received.append}
        self.assertTrue(owner.read_input())
        self.assertEqual(received, [select.EPOLLERR])
        owner.inputs = {8: ('axp20x-pek', 116)}
        with self.assertRaises(RuntimeError):
            owner.read_input()

    def test_unlocked_ring_wake_wins_over_same_batch_power_toggle(self):
        power_read, power_write = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
        ring_read, ring_write = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
        guard = select.epoll()
        try:
            for fd in (power_read, ring_read):
                guard.register(fd, select.EPOLLIN)
            owner = owner_module.Owner.__new__(owner_module.Owner)
            owner.guard = guard
            owner.inputs = {power_read: ('axp20x-pek', 116), ring_read: ('gpio-keys', 143)}
            owner.extra_events = {}
            owner.settings = None
            owner.preparing = False
            owner.gate = SimpleNamespace(locked=False)
            effects = []
            owner.normal = effects.append
            owner.button_packets = lambda *_: effects.append('press')
            os.write(ring_write, owner_module.EVENT.pack(10, 0, 1, 143, 1))
            os.write(power_write, owner_module.EVENT.pack(10, 100, 1, 116, 1))
            owner.read_input()
            self.assertEqual(effects, ['press', 'wake'])
        finally:
            guard.close()
            for fd in (power_read, power_write, ring_read, ring_write):
                os.close(fd)

    def test_power_volume_burst_crossing_reads_uses_event_time_in_either_descriptor_order(self):
        for reversed_order in (False, True):
            with self.subTest(reversed_order=reversed_order):
                power_read, power_write = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
                volume_read, volume_write = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
                try:
                    guard = select.epoll()
                    ordered = ((volume_read, ('volume', 0)), (power_read, ('axp20x-pek', 116))) if reversed_order else (
                        (power_read, ('axp20x-pek', 116)), (volume_read, ('volume', 0)))
                    for fd, _ in ordered:
                        guard.register(fd, select.EPOLLIN)
                    policy = __import__('runpy').run_path(str(SOURCE.with_name('deep-wake-code.py')))
                    effects = []
                    owner = owner_module.Owner.__new__(owner_module.Owner)
                    owner.gate = policy['DeepWakeCode'](3, lambda keys: keys == (116, 115, 116),
                                                        effects.append, lambda: effects.append('red'))
                    owner.gate.completed_sleep()
                    owner.guard, owner.inputs = guard, dict(ordered)
                    owner.extra_events = {}
                    owner.settings = None
                    owner.preparing = False
                    owner.pending_arm = None
                    owner.dark = True
                    owner.input_after_ns = 0
                    os.write(power_write, b''.join(owner_module.EVENT.pack(9, n, 0, 0, 0)
                                                   for n in range(64)))
                    for key, down, up, sink in ((116, 0, 100_000, power_write),
                            (116, 200_000, 300_000, power_write),
                            (115, 400_000, 500_000, volume_write),
                            (116, 600_000, 700_000, power_write)):
                        os.write(sink, owner_module.EVENT.pack(10, down, 1, key, 1))
                        os.write(sink, owner_module.EVENT.pack(10, up, 1, key, 0))
                    owner.read_input()
                    self.assertEqual(effects, ['entry', 'unlock'])
                    self.assertFalse(owner.gate.locked)
                    guard.close()
                finally:
                    for fd in (power_read, power_write, volume_read, volume_write):
                        os.close(fd)


class IndicatorOwnership(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='wake-led-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.led = self.root / 'led'
        self.led.mkdir()
        for name, value in {'trigger': 'none [pattern]', 'brightness': '0',
                            'max_brightness': '1', 'repeat': '-1', 'pattern': ''}.items():
            (self.led / name).write_text(value)
        self.scheduled = []
        self.state = {'DIRECTORY': self.root,
                      'atomic_write': lambda path, value: path.write_text(json.dumps(value)),
                      'private_read': lambda path: json.loads(path.read_text())}
        self.pulse = owner_module.RedPulse(self.state,
            lambda delay, callback: self.scheduled.append((delay, callback)), self.led)

    def test_finite_pulse_returns_idle_trigger_and_repeat_without_display(self):
        self.assertTrue(self.pulse.start())
        self.assertEqual((self.led / 'pattern').read_text().split(), self.pulse.PATTERN.split())
        self.assertEqual((self.led / 'repeat').read_text().strip(), '1')
        self.scheduled[0][1]()
        self.assertEqual((self.led / 'brightness').read_text().strip(), '0')
        self.assertEqual((self.led / 'pattern').read_text().strip(), '')
        self.assertEqual((self.led / 'trigger').read_text().strip(), 'pattern')
        self.assertEqual((self.led / 'repeat').read_text().strip(), '-1')

    def test_existing_or_new_warning_is_never_restored_over(self):
        (self.led / 'pattern').write_text('1 1000 0 1000')
        self.assertFalse(self.pulse.start())
        self.assertEqual(self.scheduled, [])
        (self.led / 'pattern').write_text('')
        self.assertTrue(self.pulse.start())
        (self.led / 'pattern').write_text('1 1000 0 1000')
        self.scheduled[0][1]()
        self.assertEqual((self.led / 'pattern').read_text(), '1 1000 0 1000')

    def test_interrupted_owned_pulse_restores_on_next_owner_start(self):
        self.assertTrue(self.pulse.start())
        owner_module.RedPulse(self.state, lambda *_: None, self.led)
        self.assertFalse(self.pulse.record.exists())
        self.assertEqual((self.led / 'repeat').read_text().strip(), '-1')


if __name__ == '__main__':
    unittest.main()
