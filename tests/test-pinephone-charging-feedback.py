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

    def capture(self, command, **kwargs):
        self.calls.append(command)
        return subprocess.CompletedProcess(command, 0)

    def cue_count(self):
        return sum(command[-1] == '(emacsos-pinephone-power-changed t)' for command in self.calls)

    def test_connection_cues_once_despite_refresh_full_inhibit_and_resume(self):
        feedback = Feedback()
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
            restarted = Feedback()
            self.state = (True, True)
            restarted.handle(event(), (0, 1))
        self.assertEqual(self.cue_count(), 1)

    def test_full_plug_waits_for_charging_and_real_disconnect_rearms(self):
        feedback = Feedback()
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
        feedback = Feedback()
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        with patch.dict(Feedback.__init__.__globals__,
                        power_state=lambda: (_ for _ in ()).throw(OSError('unavailable'))):
            feedback.handle(event('axp20x-usb', 0), (0, 1))
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.assertEqual(self.cue_count(), 2)

    def test_queued_offline_snapshots_do_not_duplicate_reconnect_cue(self):
        feedback = Feedback()
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1, sequence=11), (0, 1))
        # These offline snapshots were queued before a fast physical replug.
        feedback.handle(event('axp20x-usb', 0, sequence=12), (0, 1))
        feedback.handle(event(sequence=13), (0, 1))
        feedback.handle(event('axp20x-usb', 0, sequence=14), (0, 1))
        feedback.handle(event('axp20x-usb', 1, sequence=15), (0, 1))
        self.assertEqual(self.cue_count(), 2)

    def test_battery_snapshot_cannot_rearm_a_connection_ahead_of_usb_events(self):
        feedback = Feedback()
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
                feedback = Feedback()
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
                    feedback = Feedback()
                    (supply / 'present').write_bytes(b'1')
                    (battery / 'status').write_bytes(b'Charging')
                    feedback.handle(event('axp20x-usb', 1, sequence=11), (0, 1))
                    self.assertEqual(self.cue_count(), 0)
                    feedback.handle(event('axp20x-usb', 0, sequence=12), (0, 1))
                    feedback.handle(event('axp20x-usb', 1, sequence=13), (0, 1))
                    self.assertEqual(self.cue_count(), 1)

    def test_startup_queued_edges_are_older_than_baseline(self):
        self.state = (True, True)
        feedback = Feedback()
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
            feedback = Feedback()
        self.state = (True, True)
        feedback.handle(event('axp20x-usb', 1, sequence=11), (0, 1))
        self.assertEqual(self.cue_count(), 1)

    def test_overflow_rebaselines_quietly_and_truncation_cannot_cue(self):
        import errno
        import socket
        from unittest.mock import Mock
        feedback = Feedback()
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
        feedback = Feedback()
        self.state = (True, True)
        feedback.handle(event(), (1234, 1))
        feedback.handle(event('unrelated'), (0, 1))
        with patch.dict(Feedback.__init__.__globals__,
                        power_state=lambda: (_ for _ in ()).throw(OSError('unavailable'))):
            feedback.handle(event(), (0, 1))
        self.assertEqual(self.calls, [])

    def test_failed_client_is_not_replayed_and_is_bounded(self):
        feedback = Feedback()
        self.state = (True, True)
        with patch.object(subprocess, 'run', side_effect=subprocess.TimeoutExpired('fixture', 2)) as run:
            feedback.handle(event('axp20x-usb', 1), (0, 1))
            feedback.handle(event('axp20x-usb', 1), (0, 1))
        self.assertTrue(run.call_args_list[0].args[0][-1].endswith(' t)'))
        self.assertTrue(run.call_args_list[1].args[0][-1].endswith(' nil)'))
        self.assertEqual(run.call_args.kwargs['timeout'], 2)


if __name__ == '__main__':
    unittest.main()
