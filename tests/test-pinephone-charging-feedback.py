"""Fixed kernel event inputs with private client sinks; no real power or haptics."""
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

MODULE = runpy.run_path(str(Path(__file__).resolve().parents[1] /
                           'deploy/pinephone/openrc-power-monitor'))
Feedback = MODULE['ChargingFeedback']


def event(name='axp20x-battery', present=None, sequence=11):
    fields = ['change@/devices/power_supply/' + name, 'SUBSYSTEM=power_supply',
              'POWER_SUPPLY_NAME=' + name, 'SEQNUM=' + str(sequence)]
    if present is not None:
        fields.append('POWER_SUPPLY_PRESENT=' + str(present))
    return '\0'.join(fields).encode() + b'\0'


class ChargingTests(unittest.TestCase):
    def setUp(self):
        self.state = (False, False)
        self.calls = []
        self.power = patch.dict(Feedback.__init__.__globals__, power_state=lambda: self.state,
                                read_limited=lambda path, limit: b'10\n')
        self.power.start()
        self.client = patch.object(subprocess, 'run', side_effect=self.capture)
        self.client.start()
        self.addCleanup(self.power.stop)
        self.addCleanup(self.client.stop)

    def notify(self, cue):
        try:
            subprocess.run(["fixture", "(emacsos-pinephone-power-changed " + ("t)" if cue else "nil)")], timeout=2)
        except subprocess.SubprocessError:
            pass

    def capture(self, command, **kwargs):
        self.calls.append(command)
        return subprocess.CompletedProcess(command, 0)

    def cue_count(self):
        return sum(command[-1] == '(emacsos-pinephone-power-changed t)' for command in self.calls)

    def test_connection_cues_once_despite_refresh_full_inhibit_and_resume(self):
        feedback = Feedback(self.notify)
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        for state in [(True, True), (True, False), (True, True)] * 3:
            self.state = state
            feedback.handle(event('axp20x-usb', 1), (0, 1))
            feedback.handle(event(), (0, 1))
        self.assertEqual(self.cue_count(), 1)
        # Restart while plugged, including a full/inhibited baseline, is quiet.
        for charging in (True, False):
            self.state = (True, charging)
            restarted = Feedback(self.notify)
            self.state = (True, True)
            restarted.handle(event(), (0, 1))
        self.assertEqual(self.cue_count(), 1)

    def test_full_plug_waits_for_charging_and_real_disconnect_rearms(self):
        feedback = Feedback(self.notify)
        self.state = (True, False)
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.assertEqual(self.cue_count(), 0)
        self.state = (True, True)
        feedback.handle(event(), (0, 1))
        # Offline event remains meaningful after a fast replug updated sysfs.
        feedback.handle(event('axp20x-usb', 0), (0, 1))
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.assertEqual(self.cue_count(), 2)

    def test_disconnect_rearms_even_when_battery_read_is_unavailable(self):
        feedback = Feedback(self.notify)
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        with patch.dict(Feedback.__init__.__globals__,
                        power_state=lambda: (_ for _ in ()).throw(OSError('unavailable'))):
            feedback.handle(event('axp20x-usb', 0), (0, 1))
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.assertEqual(self.cue_count(), 2)

    def test_queued_offline_snapshots_do_not_duplicate_reconnect_cue(self):
        feedback = Feedback(self.notify)
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1, sequence=11), (0, 1))
        # These offline snapshots were queued before a fast physical replug.
        feedback.handle(event('axp20x-usb', 0, sequence=12), (0, 1))
        feedback.handle(event(sequence=13), (0, 1))
        feedback.handle(event('axp20x-usb', 0, sequence=14), (0, 1))
        feedback.handle(event('axp20x-usb', 1, sequence=15), (0, 1))
        self.assertEqual(self.cue_count(), 2)

    def test_battery_snapshot_cannot_rearm_a_connection_ahead_of_usb_events(self):
        feedback = Feedback(self.notify)
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.state = (False, False)
        feedback.handle(event(), (0, 1))
        self.state = (True, True)
        feedback.handle(event(), (0, 1))
        self.assertEqual(self.cue_count(), 1)
        feedback.handle(event('axp20x-usb', 0), (0, 1))
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.assertEqual(self.cue_count(), 2)

    def test_known_offline_startup_ignores_unavailable_battery_status(self):
        with TemporaryDirectory(prefix='charging-startup-') as directory:
            root = Path(directory)
            supply, battery, sequence = root / 'usb', root / 'battery', root / 'sequence'
            supply.mkdir()
            battery.mkdir()
            (supply / 'present').write_bytes(b'0')
            sequence.write_bytes(b'10')
            def private_path(value):
                return sequence if str(value) == '/sys/kernel/uevent_seqnum' else Path(value)
            with patch.dict(Feedback.__init__.__globals__, SUPPLY=supply, BATTERY=battery,
                            Path=private_path, power_state=MODULE['power_state'],
                            read_limited=MODULE['read_limited']):
                # Actual bounded file reads: presence is known, status is absent.
                feedback = Feedback(self.notify)
                (supply / 'present').write_bytes(b'1')
                (battery / 'status').write_bytes(b'Charging')
                feedback.handle(event('axp20x-usb', 1), (0, 1))
                feedback.handle(event('axp20x-usb', 1), (0, 1))
            self.assertEqual(self.cue_count(), 1)

    def test_unknown_startup_presence_or_plugged_status_stays_quiet(self):
        for missing in ('presence', 'status'):
            with self.subTest(missing=missing), TemporaryDirectory(prefix='charging-unknown-') as directory:
                self.calls.clear()
                root = Path(directory)
                supply, battery, sequence = root / 'usb', root / 'battery', root / 'sequence'
                supply.mkdir()
                battery.mkdir()
                sequence.write_bytes(b'10')
                if missing != 'presence':
                    (supply / 'present').write_bytes(b'1')
                if missing != 'status':
                    (battery / 'status').write_bytes(b'Charging')
                def private_path(value):
                    return sequence if str(value) == '/sys/kernel/uevent_seqnum' else Path(value)
                with patch.dict(Feedback.__init__.__globals__, SUPPLY=supply, BATTERY=battery,
                                Path=private_path, power_state=MODULE['power_state'],
                                read_limited=MODULE['read_limited']):
                    feedback = Feedback(self.notify)
                    (supply / 'present').write_bytes(b'1')
                    (battery / 'status').write_bytes(b'Charging')
                    feedback.handle(event('axp20x-usb', 1, sequence=11), (0, 1))
                    self.assertEqual(self.cue_count(), 0)
                    feedback.handle(event('axp20x-usb', 0, sequence=12), (0, 1))
                    feedback.handle(event('axp20x-usb', 1, sequence=13), (0, 1))
                    self.assertEqual(self.cue_count(), 1)

    def test_startup_queued_edges_are_older_than_baseline(self):
        self.state = (True, True)
        feedback = Feedback(self.notify)
        feedback.handle(event('axp20x-usb', 0, sequence=9), (0, 1))
        feedback.handle(event('axp20x-usb', 1, sequence=10), (0, 1))
        feedback.handle(event(sequence=11), (0, 1))
        self.assertEqual(self.cue_count(), 0)

    def test_initialization_retries_incompatible_sequence_and_presence(self):
        states = iter([(True, False), (False, False)])
        sequences = iter([b'9', b'10', b'10', b'10'])
        with patch.dict(Feedback.__init__.__globals__,
                        power_state=lambda: next(states),
                        read_limited=lambda *args: next(sequences)):
            feedback = Feedback(self.notify)
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1, sequence=11), (0, 1))
        self.assertEqual(self.cue_count(), 1)

    def test_overflow_rebaselines_quietly_and_truncation_cannot_cue(self):
        import errno
        import socket
        from unittest.mock import Mock
        feedback = Feedback(self.notify)
        self.state = (True, True)
        source = Mock()
        source.recvmsg.side_effect = OSError(errno.ENOBUFS, 'lost events')
        feedback.receive(source)
        feedback.handle(event(), (0, 1))
        source.recvmsg.side_effect = None
        source.recvmsg.return_value = (event('axp20x-usb', 0), [], socket.MSG_TRUNC, (0, 1))
        feedback.receive(source)
        feedback.handle(event(), (0, 1))
        self.assertEqual(self.cue_count(), 0)

    def test_non_kernel_unrelated_and_read_failure_do_not_cue(self):
        feedback = Feedback(self.notify)
        self.state = (True, True)
        feedback.handle(event(), (1234, 1))
        feedback.handle(event('unrelated'), (0, 1))
        with patch.dict(Feedback.__init__.__globals__,
                        power_state=lambda: (_ for _ in ()).throw(OSError('unavailable'))):
            feedback.handle(event(), (0, 1))
        self.assertEqual(self.calls, [])

    def test_failed_notify_does_not_replay_the_connection_cue(self):
        feedback = Feedback(self.notify)
        self.state = (True, True)
        with patch.object(subprocess, 'run', side_effect=subprocess.TimeoutExpired('fixture', 2)) as run:
            feedback.handle(event('axp20x-usb', 1), (0, 1))
            feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.assertTrue(run.call_args_list[0].args[0][-1].endswith(' t)'))
        self.assertTrue(run.call_args_list[1].args[0][-1].endswith(' nil)'))

class ClientTests(unittest.TestCase):
    def test_held_client_does_not_delay_actual_power_and_ring_dispatch(self):
        import ast
        import os
        import select
        import sys
        import time
        client_type = MODULE['ChargingClient']
        guard = select.epoll()
        release, writer = os.pipe()
        child = None
        actual_popen = subprocess.Popen
        def held(command, **kwargs):
            nonlocal child
            self.assertEqual(command[:7], ['/usr/bin/timeout', '-s', 'TERM', '-k', '1', '2', '/usr/bin/emacsclient'])
            child = actual_popen([sys.executable, '-c', 'import os,sys; os.read(int(sys.argv[1]),1)', str(release)],
                                 pass_fds=(release,), **kwargs)
            return child
        # Execute the production ready-batch body, retaining its input parser and
        # press-before-ring precedence, with only private kernel/client sinks.
        tree = ast.parse(Path(MODULE['__file__']).read_text())
        main = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == 'main')
        loop = next(node for node in main.body if isinstance(node, ast.While))
        dispatch = ast.FunctionDef(name='dispatch', args=ast.arguments(posonlyargs=[], args=[ast.arg(arg=name) for name in
                    ('ready', 'power_events', 'charging_feedback', 'charging_client', 'inputs', 'resync')],
                    kwonlyargs=[], kw_defaults=[], defaults=[]), body=loop.body[1:-1], decorator_list=[])
        namespace = dict(MODULE)
        exec(compile(ast.fix_missing_locations(ast.Module(body=[dispatch], type_ignores=[])), '<native-ready-batch>', 'exec'), namespace)
        class PowerSource:
            def fileno(self): return -1
        calls = []
        inputs = {}
        pipes = []
        try:
            for name, key in MODULE['INPUTS'].items():
                reader, pipe_writer = os.pipe()
                pipes.extend((reader, pipe_writer))
                inputs[reader] = (name, key)
                os.write(pipe_writer, MODULE['EVENT'].pack(0, 0, 1, key, 1))
                guard.register(reader, select.EPOLLIN)
            client = client_type(guard)
            with patch.object(subprocess, 'Popen', side_effect=held), patch.object(subprocess, 'run', side_effect=lambda command, **kw: calls.append(command)):
                start = time.monotonic()
                client.request(True)
                self.assertIsNone(child.poll())
                ready = guard.poll(.2)
                namespace['dispatch'](ready, PowerSource(), None, client, inputs, set())
                self.assertEqual([command[-1] for command in calls], ['press', 'wake'])
                self.assertLess(time.monotonic() - start, .5)
                self.assertIsNone(child.poll())
                os.write(writer, b'1')
                self.assertIn((client.fd, select.EPOLLIN), guard.poll(1))
                client.complete()
                self.assertIsNone(client.process)
                self.assertIsNone(client.fd)
        finally:
            if child is not None and child.poll() is None:
                child.kill()
                child.wait()
            for fd in (release, writer, *pipes): os.close(fd)
            guard.close()

    def test_native_timeout_reaps_a_held_client_without_replay(self):
        import os
        import select
        import sys
        import time
        actual_popen = subprocess.Popen
        reader, writer = os.pipe()
        guard = select.epoll()
        process = None
        def held(command, **kwargs):
            nonlocal process
            # Keep the production timeout policy; replace only the fixed client
            # with a private pipe reader so this fixture has no Emacs effects.
            process = actual_popen(command[:6] + [sys.executable, '-c',
                    'import os,sys; os.read(int(sys.argv[1]),1)', str(reader)],
                    pass_fds=(reader,), **kwargs)
            return process
        try:
            client = MODULE['ChargingClient'](guard)
            with patch.object(subprocess, 'Popen', side_effect=held) as launch:
                start = time.monotonic()
                client.request(True)
                self.assertIsNone(process.poll())
                self.assertIn((client.fd, select.EPOLLIN), guard.poll(4))
                client.complete()
                self.assertEqual(process.returncode, 124)
                self.assertLess(time.monotonic() - start, 4)
                self.assertIsNone(client.process)
                self.assertIsNone(client.fd)
                client.start()
                self.assertEqual(launch.call_count, 1)
        finally:
            if process is not None and process.poll() is None:
                process.kill()
                process.wait()
            os.close(reader)
            os.close(writer)
            guard.close()

    def test_refresh_bursts_coalesce_and_distinct_cues_survive_failed_attempt(self):
        from unittest.mock import Mock
        import os
        guard = Mock()
        processes = [Mock(pid=101), Mock(pid=102)]
        processes[0].wait.return_value = 124
        processes[1].wait.return_value = 0
        with patch.object(subprocess, 'Popen', side_effect=processes) as launch, patch.object(os, 'pidfd_open', side_effect=[91, 92]), patch.object(os, 'close') as close:
            client = MODULE['ChargingClient'](guard)
            client.request(True)
            for _ in range(100): client.request(False)
            client.request(True)
            self.assertEqual(launch.call_count, 1)
            client.complete()
            self.assertEqual(launch.call_count, 2)
            self.assertTrue(all(call.args[0][-1].endswith(' t)') for call in launch.call_args_list))
            client.complete()
            self.assertEqual(launch.call_count, 2)
            self.assertIsNone(client.process)
            self.assertEqual(close.call_count, 2)

    def test_queued_launch_failure_does_not_strand_the_next_connection(self):
        from unittest.mock import Mock
        import os
        first, third = Mock(pid=101), Mock(pid=103)
        first.wait.return_value = third.wait.return_value = 0
        with patch.object(subprocess, 'Popen', side_effect=[first, OSError('unavailable'), third]) as launch, patch.object(os, 'pidfd_open', side_effect=[91, 93]), patch.object(os, 'close'):
            client = MODULE['ChargingClient'](Mock())
            for _ in range(3): client.request(True)
            client.complete()
            self.assertEqual(launch.call_count, 3)
            self.assertIs(client.process, third)
            self.assertEqual(client.cues, 0)
            client.complete()
            self.assertEqual(launch.call_count, 3)

    def test_launch_or_pidfd_failure_cleans_up_without_replaying_cue(self):
        from unittest.mock import Mock
        import os
        for error_at in ('launch', 'pidfd'):
            with self.subTest(error_at=error_at):
                guard, child = Mock(), Mock(pid=101)
                with patch.object(subprocess, 'Popen', side_effect=OSError('unavailable') if error_at == 'launch' else None, return_value=child) as launch, patch.object(os, 'pidfd_open', side_effect=OSError('unavailable')), patch.object(os, 'killpg') as kill:
                    client = MODULE['ChargingClient'](guard)
                    client.request(True)
                    self.assertEqual(client.cues, 0)
                    self.assertIsNone(client.process)
                    if error_at == 'pidfd':
                        kill.assert_called_once()
                        child.wait.assert_called_once()
                    client.start()
                    self.assertEqual(launch.call_count, 1)


if __name__ == '__main__':
    unittest.main()
