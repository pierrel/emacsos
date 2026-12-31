"""Private filesystem and native-writer evidence models, never kernel sleep."""

import importlib.util
import os
from pathlib import Path
import tempfile
import socket
import subprocess
import sys
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[1] / 'deploy/pinephone/deep-wake-state.py'
spec = importlib.util.spec_from_file_location('deep_wake_state', SOURCE)
state = importlib.util.module_from_spec(spec)
spec.loader.exec_module(state)
BEFORE = {'boot': 1000, 'before': 890, 'after': 900}
ASLEEP = {'boot': 3000, 'before': 1900, 'after': 1910}
AWAKE = {'boot': 2000, 'before': 1890, 'after': 1900}


class PrivateState(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='deep-wake-state-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.power = self.root / 'power'
        (self.power / 'suspend_stats').mkdir(parents=True)
        (self.power / 'mem_sleep').write_text('s2idle [deep]\n')
        self.success = self.power / 'suspend_stats/success'
        self.success.write_text('32\n')
        self.boot = self.root / 'boot-id'
        self.boot.write_text('synthetic-boot\n')
        self.calls = []
        self.patches = patch.multiple(state, CONFIG=self.root / 'code.json',
             DIRECTORY=self.root / 'run', POWER=self.power, BOOT_ID=self.boot,
             OWNER_UID=os.getuid(), rpc=lambda operation, **values: self.calls.append((operation, values)))
        self.patches.start()
        self.addCleanup(self.patches.stop)
        state.initialize()
        # Synthetic sequence includes POWER; never a product default or secret.
        self.code = (116, 115, 116, 114)

    def test_wrapper_umask_allows_marker_stat_but_keeps_state_and_control_private(self):
        state.DIRECTORY.rmdir()
        previous = os.umask(0o077)
        try:
            for existing in (False, True):
                if existing:
                    state.DIRECTORY.chmod(0o700)
                state.initialize()
                self.assertEqual(state.DIRECTORY.stat().st_mode & 0o777, 0o711)
            state.atomic_write(state.DIRECTORY / 'state', {'status': 'locked'})
            self.assertEqual((state.DIRECTORY / 'state').stat().st_mode & 0o777, 0o600)
            if os.geteuid() == 0:
                with socket.socket(socket.AF_UNIX) as control:
                    control.bind(str(state.DIRECTORY / 'control'))
                    (state.DIRECTORY / 'control').chmod(0o600)
                    self.root.chmod(0o755)
                    script = '''import os,socket,sys
from pathlib import Path
root=Path(sys.argv[1]); os.setgroups([]); os.setgid(65534); os.setuid(65534)
assert (root/'state').is_file()
for action in (lambda:list(root.iterdir()),lambda:(root/'state').read_bytes(),
               lambda:(root/'state').unlink(),lambda:socket.socket(socket.AF_UNIX).connect(str(root/'control'))):
 try:action()
 except PermissionError:pass
 else:raise AssertionError('private state/control was accessible')
'''
                    subprocess.run([sys.executable, '-I', '-c', script, str(state.DIRECTORY)], check=True)
        finally:
            os.umask(previous)

    def test_initialize_rejects_unsafe_existing_directory_without_chmod(self):
        state.DIRECTORY.chmod(0o777)
        with self.assertRaises(ValueError):
            state.initialize()
        self.assertEqual(state.DIRECTORY.stat().st_mode & 0o777, 0o777)
        state.DIRECTORY.chmod(0o711)
        state.DIRECTORY.rmdir()
        state.DIRECTORY.symlink_to(self.power, target_is_directory=True)
        with self.assertRaises(OSError):
            state.initialize()

    def test_configuration_contains_verifier_and_all_three_symbols_work(self):
        state.enroll(self.code)
        config = state.configuration()
        self.assertEqual(config['length'], 4)
        self.assertEqual(set(config), {'version', 'length', 'salt', 'digest'})
        self.assertTrue(state.verify(self.code, config))
        self.assertFalse(state.verify((116, 115, 114, 114), config))
        self.assertEqual(state.CONFIG.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(str(list(self.code)), state.CONFIG.read_text())

    def test_unconfigured_path_does_not_require_owner_or_create_lock(self):
        with state.native_sleep():
            pass
        self.assertEqual(self.calls, [])
        self.assertFalse((state.DIRECTORY / 'state').exists())

    def test_pending_record_exists_before_write_and_real_evidence_locks(self):
        state.enroll(self.code)
        with patch.object(state, 'clock', side_effect=[BEFORE, ASLEEP]):
            with state.native_sleep():
                record = state.private_read(state.DIRECTORY / 'state')
                self.assertEqual(record['status'], 'pending')
                self.assertEqual(record['success'], 32)
                self.success.write_text('33\n')
        self.assertEqual(state.private_read(state.DIRECTORY / 'state'), {'status': 'locked'})
        self.assertEqual(self.calls, [('prepare', {}), ('resume', {'locked': True})])

    def test_successful_no_sleep_and_failed_write_keep_ordinary_wake(self):
        state.enroll(self.code)
        with patch.object(state, 'clock', side_effect=[BEFORE, AWAKE]):
            with state.native_sleep():
                self.success.write_text('33\n')
        self.assertFalse((state.DIRECTORY / 'state').exists())
        self.assertEqual(self.calls[-1], ('resume', {'locked': False}))
        with patch.object(state, 'clock', return_value=BEFORE):
            with self.assertRaises(OSError):
                with state.native_sleep():
                    raise OSError('synthetic kernel refusal')
        self.assertFalse((state.DIRECTORY / 'state').exists())
        self.assertEqual(self.calls[-1], ('resume', {'locked': False}))

    def test_writer_death_pending_can_be_resolved_after_resume(self):
        state.atomic_write(state.DIRECTORY / 'state', {'status': 'pending',
            'was_locked': False, 'success': 32, 'clock': BEFORE,
            'boot_id': 'synthetic-boot', 'input_after_ns': 123456789})
        self.success.write_text('33\n')
        with patch.object(state, 'clock', return_value=ASLEEP):
            self.assertTrue(state.resolve())
        self.assertEqual(state.input_boundary(), 123456789)

    def test_entry_cutoff_survives_normal_resume_and_gap_veto_keeps_ordinary_wake(self):
        state.enroll(self.code)
        with patch.object(state, 'clock', side_effect=[BEFORE, ASLEEP]), \
             patch.object(state.time, 'monotonic_ns', return_value=123456789):
            with state.native_sleep() as entering:
                self.assertNotIn('input_after_ns', state.private_read(state.DIRECTORY / 'state'))
                entering()
                self.success.write_text('33\n')
        self.assertEqual(state.input_boundary(), 123456789)
        (state.DIRECTORY / 'state').unlink()
        with patch.object(state, 'clock', return_value=BEFORE):
            with self.assertRaises(OSError):
                with state.native_sleep() as entering:
                    entering()
                    raise OSError('modeled wakeup handshake veto before mem entry')
        self.assertFalse((state.DIRECTORY / 'state').exists())
        self.assertEqual(self.calls[-1], ('resume', {'locked': False}))

    def test_legacy_lock_uses_fresh_retry_boundary_and_unconfigured_callback_is_noop(self):
        state.atomic_write(state.DIRECTORY / 'state', {'status': 'locked'})
        with patch.object(state.time, 'monotonic_ns', return_value=999):
            self.assertEqual(state.input_boundary(), 999)
        with state.native_sleep() as entering:
            entering()
        self.assertEqual(state.private_read(state.DIRECTORY / 'state'), {'status': 'locked'})

    def test_pending_evidence_cannot_supply_an_input_boundary_before_resolution(self):
        state.atomic_write(state.DIRECTORY / 'state', {'status': 'pending',
            'was_locked': False, 'success': 32, 'clock': BEFORE,
            'boot_id': 'synthetic-boot', 'input_after_ns': 123})
        with self.assertRaisesRegex(ValueError, 'not resolved'):
            state.input_boundary()
        self.assertFalse(state.resolve())
        self.assertFalse((state.DIRECTORY / 'state').exists())

    def test_failed_resuspend_preserves_existing_lock(self):
        state.enroll(self.code)
        state.atomic_write(state.DIRECTORY / 'state', {'status': 'locked'})
        with patch.object(state, 'clock', return_value=BEFORE):
            with self.assertRaises(OSError):
                with state.native_sleep():
                    raise OSError('synthetic admission failure')
        self.assertTrue(state.resolve())

    def test_unsafe_config_is_error_and_never_silently_disabled(self):
        state.enroll(self.code)
        state.CONFIG.chmod(0o644)
        with self.assertRaises(ValueError):
            state.configuration()
        state.CONFIG.unlink()
        state.CONFIG.symlink_to(self.boot)
        with self.assertRaises(OSError):
            state.configuration()

    def test_s2idle_and_debug_test_are_not_accepted_deep_sleep(self):
        state.enroll(self.code)
        (self.power / 'mem_sleep').write_text('[s2idle] deep\n')
        with self.assertRaises(ValueError):
            with state.native_sleep():
                self.fail('s2idle reached the writer')
        (self.power / 'mem_sleep').write_text('s2idle [deep]\n')
        (self.power / 'pm_test').write_text('none [core]\n')
        with self.assertRaises(ValueError):
            with state.native_sleep():
                self.fail('debug suspend reached the writer')
        self.assertEqual(self.calls, [])


if __name__ == '__main__':
    unittest.main()
