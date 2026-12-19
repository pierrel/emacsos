"""Causal collector lifecycle and real private-file controls; no GPS or network."""
import datetime
import fcntl
import json
import os
from pathlib import Path
import pwd
import stat
import tempfile
import types
import unittest
from unittest.mock import patch

SOURCE = Path('/source/openrc-location')


class Provider:
    def __init__(self, baseline=1):
        self.baseline = baseline
        self.calls = []
        self.valid_owner = True
        self.on_setup = lambda *_: None
        self.on_location = nmea
    def status(self): return self.baseline, 1 | 4 | 16, False
    def current(self): return self.valid_owner
    def setup(self, sources, signals, timeout):
        self.calls.append((sources, timeout))
        assert signals is False
        self.on_setup(sources, timeout)
    def location(self, timeout): return self.on_location()


def nmea(when=None, talker='GP'):
    now = when or datetime.datetime.now(datetime.timezone.utc)
    body = talker + now.strftime('RMC,%H%M%S,A,1230.000,N,03430.000,E,0,0,%d%m%y,,,A')
    checksum = 0
    for char in body:
        checksum ^= ord(char)
    return '$' + body + '*' + f'{checksum:02X}'



class Location(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.module = types.ModuleType('location_under_test')
        exec(compile(SOURCE.read_text(), str(SOURCE), 'exec'), self.module.__dict__)
        self.m = self.module
        self.m.DIRECTORY = self.root / 'trusted'
        self.m.LOCK = self.root / 'location.lock'
        self.m.PAUSE = self.root / 'pause'
        self.m.CALL_LOCK = self.root / 'call.lock'
        self.user = pwd.getpwnam('emacsos-lab')
        self.home = self.root / 'home'
        self.home.mkdir(mode=0o700)
        os.chown(self.home, self.user.pw_uid, self.user.pw_gid)
        self.user = pwd.struct_passwd((*self.user[:5], str(self.home), self.user.pw_shell))
        real = pwd.getpwnam
        override = patch.object(self.m.pwd, 'getpwnam', side_effect=lambda name: self.user if name == 'emacsos-lab' else real(name))
        override.start()
        self.addCleanup(override.stop)
        self.now = [0]
        self.state = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: self.now[0])
        self.pause = [False]
        self.published = []
        self.finished = []

    def test_restart_and_success_spacing(self):
        self.now[0] = 300
        self.assertTrue(self.state.begin())
        self.state.stopped()
        self.now[0] = 325
        self.state.success()
        restarted = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: self.now[0])
        self.now[0] = 600
        self.assertFalse(restarted.begin())
        self.now[0] = 625
        self.assertTrue(restarted.begin())

    def test_restart_inflight_latches_fault(self):
        self.now[0] = 300
        self.assertTrue(self.state.begin())
        restarted = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: 900)
        self.assertFalse(restarted.begin())
        self.assertTrue((self.m.DIRECTORY / 'disabled').exists())

    def test_power_loss_preserves_old_boot_for_explicit_reconciliation(self):
        self.now[0] = 300
        self.assertTrue(self.state.begin())
        self.assertFalse(self.m.disabled())
        # Power loss leaves the durable unfinished record before fault publication.
        self.m.Admission(self.m.DIRECTORY, 'boot2', lambda: 900)
        self.assertTrue(self.m.disabled())
        fault_boot = self.m.read_record(self.state.path)['boot']
        provider = Provider()
        self.m.reconcile('boot2', lambda: 900, lambda: provider)
        self.assertEqual(fault_boot, 'boot1')
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertFalse(self.m.disabled())
        self.assertEqual(self.m.read_record(self.state.path)['boot'], 'boot2')

    def test_prior_boot_latch_preserves_clean_phase_provenance(self):
        self.state.fault()
        self.m.Admission(self.m.DIRECTORY, 'boot2', lambda: 900)
        self.assertEqual(self.m.read_record(self.state.path)['boot'], 'boot1')
        self.assertTrue(self.m.disabled())

    def old_fault(self):
        self.now[0] = 300
        self.assertTrue(self.state.begin())
        self.state.fault()

    def test_reconciliation_keeps_fault_until_ordered_ack_and_resets_spacing(self):
        self.old_fault()
        provider = Provider()
        provider.on_location = lambda: self.fail('reconciliation must not acquire a fix')
        def setup(*_args):
            self.assertTrue(self.m.disabled())
            self.assertEqual(self.m.read_record(self.state.path)['boot'], 'boot2')
        provider.on_setup = setup
        self.now[0] = 900
        self.m.reconcile('boot2', lambda: self.now[0], lambda: provider)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertFalse(self.m.disabled())
        value = self.m.read_record(self.state.path)
        self.assertEqual((value['boot'], value['phase'], value['reconciled_from_boot']),
                         ('boot2', 'off', 'boot1'))
        restarted = self.m.Admission(self.m.DIRECTORY, 'boot2', lambda: self.now[0])
        self.now[0] = 1199
        self.assertFalse(restarted.begin())
        self.now[0] = 1200
        self.assertTrue(restarted.begin())

    def test_uncertain_reconciliation_cannot_be_retried_on_same_boot(self):
        self.old_fault()
        provider = Provider()
        def setup(sources, _timeout):
            if sources == 5: raise TimeoutError('synthetic still-pending enable')
        provider.on_setup = setup
        with self.assertRaises(TimeoutError):
            self.m.reconcile('boot2', lambda: 900, lambda: provider)
        self.assertTrue(self.m.disabled())
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        with self.assertRaises(ValueError):
            self.m.reconcile('boot2', lambda: 1200,
                             lambda: self.fail('same-boot retry reached provider'))

    def test_killed_reconciliation_keeps_fault_and_consumed_boot_proof(self):
        import select
        self.old_fault()
        reader, writer = os.pipe()
        child = os.fork()
        if child == 0:
            os.close(reader)
            provider = Provider()
            def setup(sources, _timeout):
                if sources == 5:
                    os.write(writer, b'R')
                    self.m.signal.pause()
            provider.on_setup = setup
            self.m.reconcile('boot2', lambda: 900, lambda: provider)
            os._exit(1)
        os.close(writer)
        try:
            self.assertTrue(select.select([reader], [], [], 3)[0])
            self.assertEqual(os.read(reader, 1), b'R')
        finally:
            os.close(reader)
            os.kill(child, self.m.signal.SIGKILL)
            _, status = os.waitpid(child, 0)
        self.assertEqual(os.waitstatus_to_exitcode(status), -self.m.signal.SIGKILL)
        self.assertTrue(self.m.disabled())
        with self.assertRaises(ValueError):
            self.m.reconcile('boot2', lambda: 1200,
                             lambda: self.fail('killed uncertain operation was retried'))

    def test_reconciliation_restore_error_and_owner_change_keep_fault(self):
        self.old_fault()
        provider = Provider()
        def setup(sources, _timeout):
            if sources == 1: raise TimeoutError('synthetic unconfirmed restore')
        provider.on_setup = setup
        with self.assertRaises(TimeoutError):
            self.m.reconcile('boot2', lambda: 900, lambda: provider)
        self.assertTrue(self.m.disabled())
        provider.on_setup = lambda sources, _: setattr(provider, 'valid_owner', sources != 1)
        with self.assertRaises(ValueError):
            self.m.reconcile('boot3', lambda: 300, lambda: provider)
        self.assertTrue(self.m.disabled())

    def test_reconciliation_excludes_native_entry_collector_and_gnss_owner(self):
        self.old_fault()
        for path in (self.m.CALL_LOCK, self.m.DIRECTORY / 'run.lock', self.m.LOCK):
            descriptor = self.m.ownership(path)
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(BlockingIOError):
                    self.m.reconcile('boot2', lambda: 900,
                                     lambda: self.fail('busy ownership reached provider'))
                self.assertTrue(self.m.disabled())
                self.assertEqual(self.m.read_record(self.state.path)['boot'], 'boot1')
            finally:
                os.close(descriptor)

    def test_reconciliation_rejects_missing_boot_same_boot_and_foreign_gps(self):
        self.old_fault()
        with self.assertRaises(ValueError):
            self.m.reconcile('boot1', lambda: 900,
                             lambda: self.fail('live uncertain owner reached provider'))
        provider = Provider(1 | 16)
        with self.assertRaises(ValueError):
            self.m.reconcile('boot2', lambda: 900, lambda: provider)
        self.assertEqual(provider.calls, [])
        self.assertTrue(self.m.disabled())
        for invalid in (None, ''):
            value = self.m.read_record(self.state.path)
            value['boot'] = invalid
            self.m.replace_record(self.state.path, value)
            with self.assertRaises(ValueError):
                self.m.reconcile('boot2', lambda: 900,
                                 lambda: self.fail('missing boot proof reached provider'))

    def test_new_boot_waits_300_awake_seconds(self):
        self.m.Admission(self.m.DIRECTORY, 'boot2', lambda: 0)
        restarted = self.m.Admission(self.m.DIRECTORY, 'boot2', lambda: self.now[0])
        self.now[0] = 299
        self.assertFalse(restarted.begin())
        self.now[0] = 300
        self.assertTrue(restarted.begin())

    def test_crashed_tempfile_does_not_block_state(self):
        (self.m.DIRECTORY / 'lifecycle.tmp').write_text('unfinished')
        self.now[0] = 300
        self.assertTrue(self.state.begin())

    def test_sleep_timeout_persists_fault_and_yields_without_lock(self):
        descriptor = self.m.ownership()
        self.addCleanup(os.close, descriptor)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        clock = [0]
        with patch.object(self.m.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(
                self.m.time, 'sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            with self.m.prepare_sleep():
                self.assertLessEqual(clock[0], 12)
                self.assertTrue(self.m.paused())
                self.assertTrue((self.m.DIRECTORY / 'disabled').exists())
        self.assertFalse(self.m.paused())

    def test_sleep_holds_lock_until_body_returns(self):
        with self.m.prepare_sleep():
            descriptor = self.m.ownership()
            try:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                os.close(descriptor)
        descriptor = self.m.ownership()
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(descriptor)

    def test_non_object_lifecycle_latches_fault_and_yields_sleep(self):
        self.m.replace_record(self.state.path, [])
        entered = False
        with self.m.prepare_sleep():
            entered = True
            self.assertTrue(self.m.disabled())
            self.assertTrue(self.m.paused())
        self.assertTrue(entered)
        self.assertFalse(self.m.paused())

    def test_private_publish_preserves_timestamp_and_history(self):
        fix = self.m.rmc_fix(nmea())
        self.m.publish(self.user, fix)
        latest = self.home / '.local/state/emacsos-location/latest.json'
        self.assertEqual(json.loads(latest.read_text()), fix)
        self.assertEqual(stat.S_IMODE(latest.stat().st_mode), 0o600)
        self.assertEqual(latest.stat().st_uid, self.user.pw_uid)
        self.m.publish(self.user, fix)
        self.assertEqual(len(latest.with_name('history.jsonl').read_text().splitlines()), 2)

    def test_private_setgid_cache_parent_is_supported(self):
        self.home.chmod(0o2700)
        self.m.publish(self.user, self.m.rmc_fix(nmea()))
        latest = self.home / '.local/state/emacsos-location/latest.json'
        self.assertEqual(latest.stat().st_uid, self.user.pw_uid)
        self.assertEqual(stat.S_IMODE(latest.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(latest.parent.stat().st_mode), 0o2700)
        self.assertEqual(len(latest.with_name('history.jsonl').read_text().splitlines()), 1)

    def test_history_symlink_never_writes_target(self):
        descriptor = self.m.cache_directory(self.user)
        os.close(descriptor)
        outside = self.root / 'outside'
        outside.write_text('preserve')
        history = self.home / '.local/state/emacsos-location/history.jsonl'
        history.symlink_to(outside)
        with self.assertRaises(OSError):
            self.m.publish(self.user, self.m.rmc_fix(nmea()))
        self.assertEqual(outside.read_text(), 'preserve')

    def test_user_fault_fifo_cannot_delay_native_sleep(self):
        descriptor = self.m.cache_directory(self.user)
        os.close(descriptor)
        os.mkfifo(self.home / '.local/state/emacsos-location/disabled', 0o600)
        self.now[0] = 300
        self.assertTrue(self.state.begin())
        import time
        started = time.monotonic()
        with self.m.prepare_sleep():
            self.assertLess(time.monotonic() - started, 1)
            self.assertTrue((self.m.DIRECTORY / 'disabled').exists())

    def test_nmea_checksum_status_and_dated_time(self):
        self.assertIsNotNone(self.m.rmc_fix(nmea()))
        self.assertIsNone(self.m.rmc_fix(nmea()[:-2] + 'XX'))
        self.assertIsNone(self.m.rmc_fix('$GPRMC,120000,V,0,N,0,E,0,0,161226,,,A*00'))
        fix = self.m.rmc_fix('$GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*6A')
        self.assertEqual(fix['observed_at'], '1994-03-23T12:35:19+00:00')


    def capture(self, provider=None):
        self.now[0] = 300
        provider = provider or Provider()
        return self.m.capture(provider, self.state, lambda: self.now[0],
                              lambda: self.pause[0], lambda seconds: self.now.__setitem__(0, self.now[0] + seconds)), provider

    def test_fix_is_returned_only_after_confirmed_restore(self):
        fix, provider = self.capture()
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertIsNotNone(fix)
        self.assertEqual(self.now[0], 300)
        self.assertEqual(json.loads(self.state.path.read_text())['phase'], 'off')

    def test_cold_first_fix_after_old_window_is_accepted(self):
        for label, budget in (('predecessor', 60), ('current', self.m.ACQUISITION_SECONDS)):
            with self.subTest(label=label):
                self.m.DIRECTORY = self.root / label
                self.state = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: self.now[0])
                provider = Provider()
                provider.on_location = lambda: nmea() if self.now[0] >= 365 else ''
                with patch.object(self.m, 'ACQUISITION_SECONDS', budget):
                    fix, _ = self.capture(provider)
                self.assertEqual(fix is not None, label == 'current')
                self.assertEqual(self.now[0], 360 if label == 'predecessor' else 365)
                self.assertEqual(provider.calls, [(5, 30), (1, 11)])
                self.assertFalse(self.m.disabled())
                self.assertEqual(self.m.read_record(self.state.path)['phase'], 'off')

    def test_no_fix_exhausts_full_cold_window_and_restores(self):
        provider = Provider()
        provider.on_location = lambda: ''
        fix, _ = self.capture(provider)
        self.assertIsNone(fix)
        self.assertEqual(self.now[0], 1200)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertFalse(self.m.disabled())
        self.assertEqual(self.m.read_record(self.state.path)['phase'], 'off')

    def test_native_pause_after_old_window_ends_wait_and_restores(self):
        provider = Provider()
        def read():
            self.pause[0] = self.now[0] >= 370
            return ''
        provider.on_location = read
        fix, _ = self.capture(provider)
        self.assertIsNone(fix)
        self.assertLessEqual(self.now[0], 371)
        self.assertGreaterEqual(self.now[0], 370)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertFalse(self.m.disabled())
        self.assertEqual(self.m.read_record(self.state.path)['phase'], 'off')

    def test_qmi_stop_ack_within_provider_window_is_not_abandoned(self):
        for delay in (9, 10):
            for label, budget in (('old', 8), ('current', self.m.RESTORE_SECONDS)):
                with self.subTest(delay=delay, budget=label):
                    self.m.DIRECTORY = self.root / f'{label}-{delay}'
                    self.state = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: self.now[0])
                    def setup(sources, signals, timeout):
                        if sources == 1:
                            self.now[0] += min(delay, timeout)
                            if timeout < delay:
                                raise TimeoutError('synthetic QMI stop reply not yet delivered')
                    provider = self.adapter(setup, lambda **_: {4: nmea()})
                    with patch.object(self.m, 'RESTORE_SECONDS', budget):
                        if label == 'old':
                            with self.assertRaises(TimeoutError):
                                self.capture(provider)
                            self.assertTrue(self.m.disabled())
                            self.assertEqual(self.m.read_record(self.state.path)['phase'], 'enabling')
                        else:
                            fix, _ = self.capture(provider)
                            self.assertIsNotNone(fix)
                            self.assertFalse(self.m.disabled())
                            self.assertEqual(self.m.read_record(self.state.path)['phase'], 'off')
                            self.assertEqual(self.now[0], 300 + delay)

    def test_foreign_gps_is_not_owned(self):
        fix, provider = self.capture(Provider(1 | 16))
        self.assertIsNone(fix)
        self.assertEqual(provider.calls, [])

    def test_provider_cached_talkers_skip_outside_window_and_keep_fresh_fix(self):
        for label, offset in (('stale', -600), ('future', 600)):
            with self.subTest(label=label):
                self.m.DIRECTORY = self.root / label
                self.state = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: self.now[0])
                outside = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=offset)
                provider = self.adapter(lambda *_args, **_kwargs: None,
                    lambda **_: {4: nmea(outside, 'GP') + '\r\n' + nmea(talker='GN')})
                earliest = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
                fix, _ = self.capture(provider)
                self.assertIsNotNone(fix)
                self.assertGreaterEqual(datetime.datetime.fromisoformat(fix['observed_at']), earliest)
                self.assertLessEqual(datetime.datetime.fromisoformat(fix['observed_at']),
                                     datetime.datetime.now(datetime.timezone.utc))
                self.assertFalse(self.m.disabled())
                self.assertEqual(self.m.read_record(self.state.path)['phase'], 'off')

    def test_only_outside_window_rmc_does_not_become_a_fix(self):
        for label, offset in (('stale', -600), ('future', 600)):
            with self.subTest(label=label):
                self.m.DIRECTORY = self.root / label
                self.state = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: self.now[0])
                outside = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=offset)
                provider = self.adapter(lambda *_args, **_kwargs: None,
                                        lambda **_: {4: nmea(outside)})
                fix, _ = self.capture(provider)
                self.assertIsNone(fix)
                self.assertEqual(self.now[0], 1200)
                self.assertFalse(self.m.disabled())
                self.assertEqual(self.m.read_record(self.state.path)['phase'], 'off')

    def adapter(self, setup, location):
        """Exercise the actual adapter methods with a controlled D-Bus endpoint."""
        daemon = types.SimpleNamespace(GetNameOwner=lambda *_a, **_k: ':1.2')
        interface = types.SimpleNamespace(Setup=setup, GetLocation=location)
        properties = {'Enabled': 1, 'Capabilities': 5, 'SignalsLocation': False}
        manager = types.SimpleNamespace(GetManagedObjects=lambda **_k: {
            '/modem/0': {self.m.ModemManager.LOCATION: properties}})
        objects = {'/org/freedesktop/DBus': daemon,
                   '/org/freedesktop/ModemManager1': manager, '/modem/0': interface}
        bus = types.SimpleNamespace(get_object=lambda _owner, path: objects[path])
        dbus = types.SimpleNamespace(Interface=lambda obj, _interface: obj,
                                     UInt32=int, Boolean=bool, DBusException=RuntimeError)
        with patch.dict('sys.modules', {'dbus': dbus}):
            return self.m.ModemManager(bus)

    def test_adapter_reports_enable_and_restore_errors_without_private_messages(self):
        class Error(RuntimeError):
            def __init__(self, name):
                super().__init__('private-coordinate-canary')
                self.name = name
            def get_dbus_name(self): return self.name
        def setup(sources, signals, timeout):
            raise Error('org.freedesktop.DBus.Error.NoReply' if sources == 5 else
                        'org.freedesktop.ModemManager1.Error.Core.WrongState')
        provider = self.adapter(setup, lambda **_k: {})
        with patch.object(self.m.syslog, 'syslog') as log:
            with self.assertRaises(Error): self.capture(provider)
        messages = [call.args[-1] for call in log.call_args_list]
        self.assertIn('emacsos-location: enable failed; code=no-reply', messages)
        self.assertIn('emacsos-location: restore failed; code=wrong-state', messages)
        self.assertNotIn('private-coordinate-canary', ' '.join(messages))
        self.assertTrue(self.m.disabled())

    def test_adapter_read_failure_with_restore_ack_does_not_disable_tracking(self):
        def location(**_k): raise TimeoutError('private-coordinate-canary')
        provider = self.adapter(lambda *_a, **_k: None, location)
        with patch.object(self.m.syslog, 'syslog') as log:
            with self.assertRaises(TimeoutError): self.capture(provider)
        messages = [call.args[-1] for call in log.call_args_list]
        self.assertIn('emacsos-location: read failed; code=TimeoutError', messages)
        self.assertIn('emacsos-location: restore acknowledged', messages)
        self.assertNotIn('private-coordinate-canary', ' '.join(messages))
        self.assertFalse(self.m.disabled())
        self.assertEqual(json.loads(self.state.path.read_text())['phase'], 'off')

    def test_capture_budget_starts_after_enable_ack(self):
        provider = Provider()
        provider.on_location = lambda: ''
        provider.on_setup = lambda sources, _: self.now.__setitem__(0, self.now[0] + (29 if sources == 5 else 0))
        fix, provider = self.capture(provider)
        self.assertIsNone(fix)
        self.assertEqual(self.now[0], 1229)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertFalse(self.m.disabled())

    def test_result_dispatched_after_capture_deadline_is_discarded(self):
        provider = Provider()
        def delayed(timeout):
            self.assertLessEqual(timeout, 2)
            self.now[0] = 1200
            return nmea()
        provider.location = delayed
        fix, _ = self.capture(provider)
        self.assertIsNone(fix)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertFalse(self.m.disabled())

    def test_pause_during_enable_never_waits_for_fix(self):
        provider = Provider()
        provider.on_setup = lambda sources, _: self.pause.__setitem__(0, True)
        provider.on_location = lambda: self.fail('cancelled acquisition read a fix')
        fix, _ = self.capture(provider)
        self.assertIsNone(fix)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertEqual(self.now[0], 300)

    def test_timed_out_enable_stays_faulted_after_restore_ack_and_late_effect(self):
        provider = Provider()
        def setup(sources, timeout):
            if sources == 5:
                self.now[0] += timeout
                raise TimeoutError('synthetic still-pending remote enable')
        provider.on_setup = setup
        with self.assertRaises(TimeoutError): self.capture(provider)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertTrue(self.m.disabled())
        self.assertEqual(json.loads(self.state.path.read_text())['phase'], 'enabling')
        # A subsequently completing remote enable cannot authorize another local burst.
        provider.baseline = 5
        restarted = self.m.Admission(self.m.DIRECTORY, 'boot1', lambda: 900)
        self.assertFalse(restarted.begin())

    def test_unanswered_restore_is_finite_and_faults(self):
        provider = Provider()
        def setup(sources, timeout):
            if sources == 1:
                self.now[0] += timeout
                raise TimeoutError('synthetic unanswered restore')
        provider.on_setup = setup
        with self.assertRaises(TimeoutError): self.capture(provider)
        self.assertEqual(self.now[0], 311)
        self.assertTrue(self.m.disabled())

    def test_generation_replacement_faults_and_discards_fix(self):
        provider = Provider()
        provider.on_setup = lambda sources, _: setattr(provider, 'valid_owner', sources != 1)
        fix, _ = self.capture(provider)
        self.assertIsNone(fix)
        self.assertTrue(self.m.disabled())

    def test_native_fault_after_pause_cleared_never_publishes(self):
        provider = Provider()
        def setup(sources, _):
            if sources == 5: self.m.latch_fault()
        provider.on_setup = setup
        provider.on_location = lambda: self.fail('faulted acquisition read a fix')
        fix, _ = self.capture(provider)
        self.assertIsNone(fix)
        self.assertTrue(self.m.disabled())

    def test_publication_failure_has_no_gnss_ownership(self):
        import sys
        provider = Provider()
        clock = [300]
        dbus = types.SimpleNamespace(SystemBus=lambda: None)
        with patch.dict(sys.modules, {'dbus': dbus}), patch.object(self.m, 'ModemManager', lambda _: provider), patch.object(self.m.time, 'monotonic', side_effect=lambda: clock[0]):
            fix = self.m.burst()
        lock = self.m.ownership()
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with patch.object(self.m.subprocess, 'run', side_effect=OSError('synthetic full cache')):
                with self.assertRaises(OSError): self.m.user_action('publish', fix)
        finally: os.close(lock)
        self.assertEqual(json.loads(self.state.path.read_text())['phase'], 'off')
        self.assertFalse(self.m.disabled())

    def test_user_publication_is_bounded_and_drops_privileges(self):
        with patch.object(self.m.subprocess, 'run') as process:
            self.m.user_action('publish', self.m.rmc_fix(nmea()))
        args, kwargs = process.call_args
        self.assertEqual(args[0][-1], 'publish')
        self.assertEqual(kwargs['user'], self.user.pw_uid)
        self.assertEqual(kwargs['group'], self.user.pw_gid)
        self.assertEqual(kwargs['extra_groups'], [])
        self.assertEqual(kwargs['timeout'], 2)
        self.assertLess(len(kwargs['input']), 1024)

    def test_system_exit_during_read_still_restores(self):
        provider = Provider()
        def stop(): raise SystemExit(0)
        provider.on_location = stop
        with self.assertRaises(SystemExit): self.capture(provider)
        self.assertEqual(provider.calls, [(5, 30), (1, 11)])
        self.assertEqual(json.loads(self.state.path.read_text())['phase'], 'off')


    def test_supervised_owner_lock_prevents_duplicate_loop(self):
        descriptor = self.m.ownership(self.m.DIRECTORY / 'run.lock')
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with patch.object(self.m, 'burst', side_effect=AssertionError('duplicate attempt')):
                with self.assertRaises(BlockingIOError): self.m.run()
        finally: os.close(descriptor)

    def test_reconciliation_provider_failure_has_controlled_diagnostic(self):
        self.old_fault()
        def unavailable():
            raise TimeoutError('private-provider-canary')
        with patch.object(self.m.syslog, 'syslog') as log:
            with self.assertRaises(TimeoutError):
                self.m.reconcile('boot2', lambda: 900, unavailable)
        self.assertIn('provider failed; code=TimeoutError', str(log.call_args))
        self.assertNotIn('private-provider-canary', str(log.call_args_list))
        self.assertTrue(self.m.disabled())
        self.assertEqual(self.m.read_record(self.state.path)['boot'], 'boot1')

    def test_actual_unprivileged_publication_and_notification(self):
        import signal
        self.root.chmod(0o755)
        fix = self.m.rmc_fix(nmea())
        child = os.fork()
        if child == 0:
            try:
                signal.alarm(2)
                os.setgroups([]); os.setgid(self.user.pw_gid); os.setuid(self.user.pw_uid)
                self.m.publish(self.user, fix)
                self.m.replace_record(self.home / '.local/state/emacsos-location/disabled', {'disabled': True})
                os._exit(0)
            except BaseException:
                os._exit(1)
        _, status = os.waitpid(child, 0)
        self.assertEqual(os.waitstatus_to_exitcode(status), 0)
        latest = self.home / '.local/state/emacsos-location/latest.json'
        self.assertEqual(json.loads(latest.read_text()), fix)
        self.assertEqual(latest.stat().st_uid, self.user.pw_uid)
        self.assertTrue(latest.with_name('disabled').is_file())

    def test_actual_unprivileged_notice_clear_preserves_latest_and_history(self):
        self.root.chmod(0o755)
        self.m.publish(self.user, self.m.rmc_fix(nmea()))
        cache = self.home / '.local/state/emacsos-location'
        self.m.replace_record(cache / 'disabled', {'disabled': True},
                              self.user.pw_uid, self.user.pw_gid)
        before = {name: (cache / name).read_bytes() for name in ('latest.json', 'history.jsonl')}
        child = os.fork()
        if child == 0:
            try:
                self.m.signal.alarm(2)
                os.setgroups([]); os.setgid(self.user.pw_gid); os.setuid(self.user.pw_uid)
                self.m.sys.argv = ['location', 'clear-notification']
                self.m.main()
                os._exit(0)
            except BaseException:
                os._exit(1)
        _, status = os.waitpid(child, 0)
        self.assertEqual(os.waitstatus_to_exitcode(status), 0)
        self.assertFalse((cache / 'disabled').exists())
        self.assertEqual(before, {name: (cache / name).read_bytes() for name in before})

    def test_actual_notice_identity_is_stable_until_rearmed(self):
        self.root.chmod(0o755)
        def action(name):
            child = os.fork()
            if child == 0:
                try:
                    self.m.signal.alarm(2)
                    os.setgroups([]); os.setgid(self.user.pw_gid); os.setuid(self.user.pw_uid)
                    self.m.sys.argv = ['location', name]
                    self.m.main()
                    os._exit(0)
                except BaseException:
                    os._exit(1)
            _, status = os.waitpid(child, 0)
            self.assertEqual(os.waitstatus_to_exitcode(status), 0)
        marker = self.home / '.local/state/emacsos-location/disabled'
        action('notify')
        first = json.loads(marker.read_text())
        self.assertEqual(len(first['id']), 32)
        action('notify')
        self.assertEqual(first, json.loads(marker.read_text()))
        action('clear-notification')
        action('notify')
        self.assertNotEqual(first['id'], json.loads(marker.read_text())['id'])


    def test_native_owner_death_does_not_leave_collector_paused(self):
        import signal
        import sys
        for termination in (signal.SIGTERM, signal.SIGKILL):
            reader, writer = os.pipe()
            child = os.fork()
            if child == 0:
                os.close(reader)
                signal.signal(signal.SIGTERM, signal.SIG_DFL)
                with self.m.prepare_sleep():
                    os.write(writer, b'R')
                    signal.pause()
                os._exit(1)
            os.close(writer)
            try:
                self.assertEqual(os.read(reader, 1), b'R')
                os.kill(child, termination)
                _, status = os.waitpid(child, 0)
                self.assertEqual(os.waitstatus_to_exitcode(status), -termination)
            finally:
                os.close(reader)
            # A fresh process must reach real capture, even if the old lock inode remains.
            provider = Provider()
            self.now[0] += 600
            with patch.dict(sys.modules, {'dbus': types.SimpleNamespace(SystemBus=lambda: None)}), patch.object(
                    self.m, 'ModemManager', lambda _: provider), patch.object(
                    self.m.time, 'monotonic', side_effect=lambda: self.now[0]):
                fix = self.m.burst()
            self.assertIsNotNone(fix)
            self.assertEqual(provider.calls, [(5, 30), (1, 11)])


    def test_unowned_legacy_pause_inode_does_not_pause(self):
        self.m.PAUSE.touch(mode=0o600)
        self.assertFalse(self.m.paused())
        with self.m.prepare_sleep():
            self.assertTrue(self.m.paused())
        self.assertTrue(self.m.PAUSE.exists())
        self.assertFalse(self.m.paused())

    def test_pause_lease_blocks_entry_race_after_gnss_lock_becomes_free(self):
        import sys
        descriptor = self.m.ownership()
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        clock = [0]
        # No persistent marker is assumed: even a failed fault write must not
        # allow a fresh enable during the native owner's kernel-entry body.
        with patch.object(self.m.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(
                self.m.time, 'sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)), patch.object(
                self.m, 'latch_fault'):
            with self.m.prepare_sleep():
                self.assertLessEqual(clock[0], 12)
                self.assertTrue(self.m.paused())
                os.close(descriptor)
                with patch.dict(sys.modules, {'dbus': types.SimpleNamespace(SystemBus=lambda: None)}), patch.object(
                        self.m, 'ModemManager', side_effect=AssertionError('enable admitted during entry')):
                    self.assertIsNone(self.m.burst())
        self.assertFalse(self.m.paused())


    def test_native_waits_for_healthy_pause_probe_without_fault(self):
        probe = [self.m.ownership(self.m.PAUSE)]
        fcntl.flock(probe[0], fcntl.LOCK_SH | fcntl.LOCK_NB)
        clock = [0]
        def release(seconds):
            clock[0] += seconds
            os.close(probe[0])
            probe[0] = None
        try:
            with patch.object(self.m.time, 'monotonic', side_effect=lambda: clock[0]), patch.object(
                    self.m.time, 'sleep', side_effect=release):
                with self.m.prepare_sleep():
                    self.assertFalse(self.m.disabled())
                    self.assertTrue(self.m.paused())
                    self.assertLessEqual(clock[0], 12)
        finally:
            if probe[0] is not None: os.close(probe[0])


if __name__ == '__main__':
    unittest.main()
