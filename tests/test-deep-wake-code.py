"""Synthetic evdev-to-policy witness. This does not establish hardware sleep."""

from pathlib import Path
import runpy
import unittest


policy = runpy.run_path(str(Path(__file__).resolve().parents[1]
                           / 'deploy/pinephone/deep-wake-code.py'))
EVENT = policy['EVENT']
POWER, UP, DOWN = (policy[name] for name in ('POWER', 'UP', 'DOWN'))


class ButtonFlow(unittest.TestCase):
    def setUp(self):
        self.effects = []
        # Synthetic fixture only. There is no product default code.
        self.code = (UP, DOWN, UP)
        self.gate = policy['DeepWakeCode'](
            len(self.code), lambda entry: entry == self.code,
            lambda action: self.effects.append(('display', action)),
            lambda: self.effects.append(('red', 'pulse')))

    def packet(self, key, value, now=0):
        self.gate.packets(EVENT.pack(0, 0, 1, key, value), now)

    def tap(self, key, now=0):
        self.packet(key, 1, now)
        self.packet(key, 0, now)

    def test_blank_and_veto_control_keep_ordinary_wake(self):
        # No confirmed sleep is delivered for ordinary blank, veto or failure.
        self.tap(POWER)
        self.gate.unsolicited_wake()
        self.assertEqual(self.effects, [('display', 'press'), ('display', 'wake')])

    def test_deep_resume_wrong_expired_retry_success(self):
        self.gate.completed_sleep()
        self.gate.unsolicited_wake()  # Ring/SMS never opens entry or lights output.
        self.tap(UP)
        self.assertEqual(self.effects, [])
        self.tap(POWER, 10)
        self.tap(DOWN, 11)
        self.tap(DOWN, 11)
        self.assertEqual(self.effects, [('display', 'entry')])  # No prefix oracle.
        self.tap(DOWN, 11)
        self.assertEqual(self.effects, [('display', 'entry'), ('red', 'pulse')])
        self.tap(UP, 12)  # Wrong attempt disarmed.
        self.assertTrue(self.gate.locked)
        self.tap(POWER, 20)
        self.gate.expire(25)
        self.assertEqual(self.effects, [('display', 'entry'), ('red', 'pulse')] * 2)
        self.tap(POWER, 30)
        self.packet(UP, 1, 31)
        self.packet(UP, 2, 31)  # Autorepeat and duplicate down do not count.
        self.packet(UP, 1, 31)
        self.packet(UP, 0, 31)
        self.tap(DOWN, 32)
        self.assertTrue(self.gate.locked)
        self.packet(UP, 1, 33)
        self.assertTrue(self.gate.locked)  # Release precedes authorized wake.
        self.packet(UP, 0, 33)
        self.assertFalse(self.gate.locked)
        self.assertEqual(self.effects, [('display', 'entry'), ('red', 'pulse')] * 2
                         + [('display', 'entry'), ('display', 'unlock')])
        print('deep resume -> dark entry -> wrong/red -> dark -> timeout/red -> '
              'retry -> correct release -> display unlock; no other display output')

    def test_exact_deadline_and_overflow_cannot_unlock(self):
        self.gate.completed_sleep()
        self.tap(POWER, 0)
        self.tap(UP, 1)
        self.tap(DOWN, 2)
        self.tap(UP, 5)
        self.assertTrue(self.gate.locked)
        self.assertEqual(self.effects, [('display', 'entry'), ('red', 'pulse')])
        self.tap(POWER, 10)
        self.gate.packets(EVENT.pack(0, 0, 0, 3, 0), 11)
        self.assertTrue(self.gate.locked)
        self.assertEqual(self.effects, [('display', 'entry'), ('red', 'pulse')] * 2)

    def test_wake_symbol_first_last_and_consecutive_with_one_deadline(self):
        for code in ((POWER, UP, POWER), (POWER, POWER, DOWN), (UP, POWER, POWER)):
            with self.subTest(code=code):
                self.setUp()
                self.code = code
                self.gate.completed_sleep()
                self.tap(POWER, 10)
                self.assertEqual(self.gate.deadline, 15)
                for index, key in enumerate(code):
                    self.tap(key, 11 + index)
                    if index < len(code) - 1:
                        self.assertEqual(self.gate.deadline, 15)
                self.assertFalse(self.gate.locked)
                self.assertEqual(self.effects, [('display', 'entry'), ('display', 'unlock')])

    def test_held_arming_button_and_repeats_never_become_code(self):
        self.code = (POWER, POWER, POWER)
        self.gate.completed_sleep()
        self.packet(POWER, 1, 10)
        self.packet(POWER, 2, 11)
        self.packet(POWER, 1, 12)
        self.tap(UP, 12)  # No input counts while the arming button remains held.
        self.packet(POWER, 0, 13)
        self.assertEqual(self.gate.entry, [])
        self.assertEqual(self.gate.deadline, 15)
        self.tap(POWER, 14)
        self.gate.expire(15)
        self.assertTrue(self.gate.locked)
        self.tap(POWER, 20)  # Unlimited retry starts only after a new deliberate press.
        for now in (21, 22, 23):
            self.tap(POWER, now)
        self.assertFalse(self.gate.locked)

    def test_overflow_discards_until_report_then_requires_power_release(self):
        self.gate.completed_sleep()
        self.tap(POWER, 0)
        data = b''.join(EVENT.pack(0, 0, *event) for event in (
            (0, 3, 0), (1, POWER, 1), (1, POWER, 0), (1, UP, 1),
            (1, UP, 0), (0, 0, 0)))
        self.gate.packets(data, 1)
        self.assertIsNone(self.gate.deadline)
        self.tap(POWER, 2)  # Lost history is not permission to rearm.
        self.assertIsNone(self.gate.deadline)
        self.tap(POWER, 3)
        for key in self.code:
            self.tap(key, 4)
        self.assertFalse(self.gate.locked)

    def test_volume_started_before_arming_release_is_not_a_fresh_symbol(self):
        self.code = (UP, UP, UP)
        self.gate.completed_sleep()
        self.packet(POWER, 1, 10)
        self.packet(UP, 1, 11)
        self.packet(POWER, 0, 12)
        self.packet(UP, 0, 12)
        self.assertEqual(self.gate.entry, [])
        for now in (12, 13, 14):
            self.tap(UP, now)
        self.assertFalse(self.gate.locked)

    def test_call_interrupts_entry_and_cannot_authorize_unlock(self):
        self.gate.completed_sleep()
        self.tap(POWER, 0)
        self.tap(UP, 1)
        self.gate.cancel_entry()
        self.tap(DOWN, 2)
        self.tap(UP, 3)
        self.assertTrue(self.gate.locked)
        self.assertEqual(self.effects, [('display', 'entry')])


class SetupFlow(unittest.TestCase):
    def setUp(self):
        self.progress = []
        self.completed = []
        self.entry = policy['Enrollment'](4, False, 0, self.progress.append, self.completed.append)

    def event(self, key, value, now):
        self.entry.packets(EVENT.pack(0, 0, 1, key, value), now)

    def presence(self):
        self.entry.tick(0)
        self.event(UP, 1, 1)
        self.event(DOWN, 1, 1)
        self.entry.tick(3)
        self.event(UP, 0, 3)
        self.event(DOWN, 0, 3)

    def sequence(self, sequence, now):
        for key in sequence:
            self.event(key, 1, now)
            self.event(key, 2, now)
            self.event(key, 0, now)

    def test_enroll_and_admin_new_code_capture_all_symbols_twice_masked(self):
        self.presence()
        code = (POWER, POWER, DOWN, UP)
        self.sequence(code, 4)
        self.assertEqual(self.completed, [])
        self.sequence(code, 5)
        self.assertEqual(self.completed, [code])
        self.assertNotIn(str(code), '\n'.join(self.progress))
        self.assertTrue(any('••••' in message for message in self.progress))

    def test_mismatch_does_not_replace_existing_configuration(self):
        self.presence()
        self.sequence((POWER, UP, DOWN, POWER), 4)
        with self.assertRaises(ValueError):
            self.sequence((UP, UP, DOWN, POWER), 5)
        self.assertEqual(self.completed, [])

    def test_remove_requires_fresh_presence_and_release(self):
        self.entry = policy['Enrollment'](1, True, 0, self.progress.append, self.completed.append)
        self.entry.buttons = {UP, DOWN}
        self.entry.tick(3)  # Pre-existing held buttons cannot confirm a process request.
        self.assertEqual(self.completed, [])
        self.event(UP, 0, 3)
        self.event(DOWN, 0, 3)
        self.entry.tick(4)
        self.event(UP, 1, 5)
        self.event(DOWN, 1, 5)
        self.entry.tick(7)
        self.assertEqual(self.completed, [])
        self.event(UP, 0, 7)
        self.event(DOWN, 0, 7)
        self.assertEqual(self.completed, [None])

    def test_setup_expiry_and_lost_input_history_do_not_commit(self):
        with self.assertRaises(TimeoutError):
            self.entry.tick(120)
        self.assertEqual(self.completed, [])
        with self.assertRaises(ValueError):
            self.entry.packets(EVENT.pack(0, 0, 0, 3, 0), 1)
        self.assertEqual(self.completed, [])

    def test_delayed_release_processing_cannot_forge_two_second_presence(self):
        self.entry = policy['Enrollment'](1, True, 0, self.progress.append, self.completed.append)
        self.entry.tick(0)
        self.event(UP, 1, .100)
        self.event(DOWN, 1, .110)
        self.entry.tick(2.2)  # Releases have queued; physical hold was only .09s.
        self.event(DOWN, 0, .200)
        self.event(UP, 0, .210)
        self.assertEqual(self.completed, [])
        self.assertNotEqual(self.entry.phase, 'done')

    def test_old_queued_buttons_cannot_authorize_a_new_setup_request(self):
        self.entry = policy['Enrollment'](1, True, 10, self.progress.append, self.completed.append)
        for key, value, when in ((UP, 1, 1), (DOWN, 1, 1), (UP, 0, 4), (DOWN, 0, 4)):
            self.event(key, value, when)
        self.entry.tick(11)
        self.assertEqual(self.completed, [])


if __name__ == '__main__':
    unittest.main()
