"""Private log-to-CLI time accounting, including incomplete activity evidence."""
from importlib.machinery import SourceFileLoader
import importlib.util
from datetime import datetime
from pathlib import Path
import json
import os
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo

SOURCE = Path(__file__).resolve().parents[1] / 'deploy/pinephone/openrc-usage'
loader = SourceFileLoader('screen_usage', str(SOURCE))
spec = importlib.util.spec_from_loader(loader.name, loader)
usage = importlib.util.module_from_spec(spec)
loader.exec_module(usage)


class ScreenTimeTests(unittest.TestCase):
    zone = ZoneInfo('America/Los_Angeles')
    origin = datetime(2026, 12, 27, 23, 58, 59, tzinfo=zone).timestamp()

    def stamp(self, seconds, event, **fields):
        return {'utc': self.origin + seconds, 'boot_id': 'synthetic-boot',
                'boottime': seconds, 'monotonic_before': seconds,
                'monotonic_after': seconds, 'event': event, **fields}

    def activity(self, seconds, event, identity='1.1', observed=None):
        return self.stamp(seconds, event, activity_id=identity,
                          observed_utc=self.origin + (seconds if observed is None else observed))

    def report(self, records, end, group='day', zone=None, start=None):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            (path / 'usage.jsonl').write_text(''.join(json.dumps(r) + '\n' for r in records))
            return usage.time_report(path, self.origin if start is None else start,
                                     self.origin + end, zone or self.zone, group)

    def totals(self, report, field):
        return sum(row[field] for row in report['buckets'].values())

    def test_actual_private_append_and_cli_day_week_hour(self):
        timeline = [self.stamp(0, 'screen-off'), self.stamp(0, 'activity-ready'),
                    self.stamp(1, 'screen-on'), self.activity(16, 'activity-active'),
                    self.stamp(61, 'screen-off'), self.stamp(62, 'screen-on'),
                    self.activity(76, 'activity-idle'), self.stamp(92, 'screen-off'),
                    self.stamp(122, 'sample')]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            with patch.object(usage, 'DIRECTORY', path):
                for row in timeline:
                    fields = {k: row[k] for k in ('activity_id', 'observed_utc') if k in row}
                    with patch.object(usage, 'clock', return_value=row):
                        usage.append(row['event'], **fields)
            results = {}
            for group in ('day', 'week', 'hour'):
                run = subprocess.run(['python3', '-I', str(SOURCE), 'time-report', directory,
                                      '--from', '2026-12-27T23:58:59', '--to', '2026-12-28T00:01:01',
                                      '--timezone', str(self.zone), '--group', group],
                                     text=True, capture_output=True, check=True)
                result = json.loads(run.stdout)
                self.assertEqual(self.totals(result, 'screen_on_seconds'), 90)
                self.assertEqual(self.totals(result, 'active_estimate_seconds'), 45)
                self.assertNotIn('first_sample', result)
                self.assertNotIn('top_processes', run.stdout)
                results[group] = result
            self.assertEqual(results['day']['buckets']['2026-12-27']['screen_on_seconds'], 60)
            self.assertEqual(results['day']['buckets']['2026-12-28']['screen_on_seconds'], 30)
            self.assertEqual(results['week']['buckets']['2026-12-21']['active_estimate_seconds'], 45)
            self.assertEqual((path / 'usage.jsonl').stat().st_mode & 0o777, 0o600)

    def test_single_readiness_resets_unfinished_burst_and_preserves_old_startup(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(1, 'activity-active', '1.1'),
                self.stamp(100, 'activity-ready'),
                self.activity(101, 'activity-active', '2.1'),
                self.activity(161, 'activity-idle', '2.1'), self.stamp(200, 'sample')]
        result = self.report(rows, 200)
        self.assertEqual(self.totals(result, 'active_estimate_seconds'), 60)
        self.assertEqual(self.totals(result, 'active_unknown_seconds'), 99)
        self.assertTrue(any('no retained end' in issue for issue in result['issues']))
        historical = rows[:3] + [self.stamp(100, 'activity-startup')] + rows[3:]
        self.assertEqual(result, self.report(historical, 200))
        duplicate = rows[:4] + [self.stamp(100, 'activity-ready')] + rows[4:]
        self.assertEqual(result, self.report(duplicate, 200))

    def test_missing_idle_never_accrues_active_forever(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(1, 'activity-active')]
        rows += [self.stamp(t, 'sample') for t in range(100, 701, 100)]
        report = self.report(rows, 700)
        self.assertEqual(self.totals(report, 'active_estimate_seconds'), 0)
        self.assertEqual(self.totals(report, 'active_unknown_seconds'), 699)
        self.assertTrue(any('no retained end' in x for x in report['issues']))

    def test_delayed_idle_uses_actual_inactivity_deadline(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(1, 'activity-active')]
        rows += [self.stamp(t, 'sample') for t in range(100, 1001, 100)]
        rows += [self.activity(1000, 'activity-idle', observed=61), self.stamp(1100, 'sample')]
        self.assertEqual(self.totals(self.report(rows, 1100), 'active_estimate_seconds'), 60)

    def test_notification_wake_and_duplicate_on_do_not_extend_activity(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(1, 'activity-active'), self.stamp(10, 'screen-on'),
                self.stamp(20, 'screen-off'), self.stamp(50, 'screen-on'),
                self.activity(100, 'activity-idle', observed=61), self.stamp(110, 'sample')]
        report = self.report(rows, 110)
        self.assertEqual(self.totals(report, 'active_estimate_seconds'), 19)
        self.assertEqual(self.totals(report, 'screen_on_seconds'), 80)

    def test_old_records_and_query_edges_are_unknown(self):
        rows = [self.stamp(10, 'sample'), self.stamp(20, 'sample')]
        report = self.report(rows, 30)
        self.assertEqual(self.totals(report, 'screen_unknown_seconds'), 30)
        self.assertEqual(self.totals(report, 'active_unknown_seconds'), 30)

    def test_startup_uses_actual_power_boolean_not_active(self):
        for value, expected in [(True, 'screen-on'), (False, 'screen-off'),
                                (None, 'screen-unknown')]:
            with self.subTest(power=value), tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                probe = path / 'outputs.json'
                output = {'active': True}
                if value is not None:
                    output['power'] = value
                probe.write_text(json.dumps([output]))
                with patch.object(usage, 'DIRECTORY', path):
                    usage.screen_startup(probe)
                row = json.loads((path / 'usage.jsonl').read_text())
                self.assertEqual(row['event'], expected)
                self.assertNotIn('active', row)

    def test_physical_startup_does_not_append_a_stale_probe(self):
        source = SOURCE.with_name('openrc-session').read_text()
        start = source.index('\nfi\n', source.index('idle_pid=$!')) + len('\nfi\n')
        block = source[start:source.index("printf '%s\\n' ready", start)]
        header = ('virtual=$1; capture=$2; root=/fixture; probe_file=/fixture/probe\n'
                  'probe_sway() { printf "probe\\n" >>"$capture"; }\n'
                  'timeout() { printf "%s\\n" "$*" >>"$capture"; }\n')
        with tempfile.TemporaryDirectory() as directory:
            capture = Path(directory) / 'calls'
            for virtual in ('0', '1'):
                capture.write_text('')
                run = subprocess.run(['sh', '-c', header + block, 'startup-fixture',
                                      virtual, str(capture)], capture_output=True, text=True, timeout=3)
                self.assertEqual(run.returncode, 0, run.stderr)
                calls = capture.read_text()
                if virtual == '0':
                    self.assertEqual(calls, '')
                else:
                    self.assertIn('probe', calls)
                    self.assertIn('event screen-startup', calls)

    def test_append_rechecks_stale_checkpoint_before_final_report(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(.1, 'activity-active'),
                self.stamp(1, 'sample', display_state='blank'),
                self.stamp(2, 'screen-on'), self.activity(60.1, 'activity-idle'),
                self.stamp(61, 'sample')]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            (path / 'power-state').write_text('active\n')
            with patch.object(usage, 'DIRECTORY', path), patch.object(usage, 'RUNTIME', path):
                for row in rows:
                    fields = {k: row[k] for k in ('activity_id', 'observed_utc', 'display_state') if k in row}
                    stamp = {k: row[k] for k in ('utc', 'boot_id', 'boottime', 'monotonic_before', 'monotonic_after')}
                    with patch.object(usage, 'clock', return_value=stamp):
                        usage.append(row['event'], **fields)
            result = usage.time_report(path, self.origin, self.origin + 61, self.zone, 'day')
            self.assertEqual(self.totals(result, 'active_estimate_seconds'), 60)
            self.assertEqual(self.totals(result, 'screen_on_seconds'), 61)
            self.assertFalse(result['issues'])

    def test_blank_checkpoint_marks_missing_off_unknown_not_exact(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(1, 'activity-active'), self.stamp(10, 'sample', display_state='blank'),
                self.stamp(20, 'screen-on'), self.activity(61, 'activity-idle'),
                self.stamp(70, 'sample', display_state='active')]
        result = self.report(rows, 70)
        self.assertEqual(self.totals(result, 'active_estimate_seconds'), 0)
        self.assertEqual(self.totals(result, 'active_unknown_seconds'), 60)
        self.assertTrue(any('burst timing is unknown' in issue for issue in result['issues']))
        # A later checkpoint does not invalidate an exact earlier off transition.
        exact = rows[:3] + [self.stamp(5, 'screen-off')] + rows[3:]
        self.assertEqual(self.totals(self.report(exact, 70), 'active_estimate_seconds'), 4)

    def test_collector_restart_discards_old_display_state_until_new_transition(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.stamp(60, 'collector-start'), self.stamp(180, 'sample')]
        missing = self.report(rows, 180)
        self.assertEqual(self.totals(missing, 'screen_unknown_seconds'), 120)
        successful = self.report(rows[:3] + [self.stamp(61, 'screen-on')] + rows[3:], 180)
        self.assertEqual(self.totals(successful, 'screen_unknown_seconds'), 1)
        self.assertEqual(self.totals(successful, 'active_observed_seconds'), 179)

    def test_checkpoint_catches_lost_display_transition(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(1, 'activity-active'), self.stamp(60, 'sample', display_state='blank'),
                self.stamp(90, 'screen-on'), self.activity(100, 'activity-idle', observed=61),
                self.stamp(120, 'sample', display_state='active')]
        report = self.report(rows, 120)
        self.assertEqual(self.totals(report, 'screen_on_seconds'), 31)
        self.assertEqual(self.totals(report, 'active_estimate_seconds'), 0)
        self.assertTrue(any('checkpoint contradicts' in x for x in report['issues']))

    def test_writer_loss_marks_coverage_unknown_from_observed_gap(self):
        rows = [self.stamp(0, 'activity-ready'), self.stamp(0, 'screen-on'),
                self.activity(100, 'activity-gap', identity='0', observed=10),
                self.stamp(120, 'sample')]
        report = self.report(rows, 120)
        self.assertEqual(self.totals(report, 'active_unknown_seconds'), 110)
        self.assertTrue(any('logging gap' in x for x in report['issues']))

    def test_activity_boundary_index_avoids_repeated_full_log_visits(self):
        class Visited(list):
            visits = 0
            def __iter__(self):
                for row in super().__iter__():
                    self.visits += 1
                    yield row
        rows = Visited()
        for i in range(200):
            rows.extend([self.activity(i * 70, 'activity-active', str(i)),
                         self.activity(i * 70 + 60, 'activity-idle', str(i)),
                         self.stamp(i * 70 + 61, 'screen-off')])
        closed, _, _ = usage.activity_periods(rows, [])
        self.assertEqual(len(closed), 200)
        self.assertLessEqual(rows.visits, 3 * len(rows))

    def test_time_report_indexes_periods_once(self):
        origin = self.origin
        class Visited:
            visits = 0
            def __iter__(self):
                for i in range(1000):
                    self.visits += 1
                    yield 'synthetic-boot', origin + 2 * i, origin + 2 * i + 1
        closed = Visited()
        rows = [self.stamp(0, 'screen-on')]
        rows += [self.stamp(t, 'sample') for t in range(100, 2001, 100)]
        with patch.object(usage, 'activity_periods', return_value=(
                closed, [], [('synthetic-boot', self.origin, self.origin + 2000)])):
            result = self.report(rows, 2000)
        self.assertEqual(self.totals(result, 'active_estimate_seconds'), 1000)
        self.assertLessEqual(closed.visits, 2000)

    def test_period_index_preserves_overlapping_and_invalid_interval_math(self):
        periods = [('a', 0, 10), ('a', 5, 20), ('a', 30, 40),
                   ('a', 8, 8), ('a', 12, 3), ('b', -20, 80)]
        indexed = usage.index_periods(periods)
        for boot in ('a', 'b', 'missing'):
            for left in (-1, 0, 3, 5, 10, 19, 20, 35, 40):
                right = left + 7
                expected = sum(max(0, min(right, end) - max(left, start))
                               for identity, start, end in periods if identity == boot)
                self.assertEqual(usage.period_overlap(indexed, boot, left, right), expected)

    def test_call_idle_path_does_not_inherit_mmcli_output_limit(self):
        # Keep the actual shell limit and real writer; isolate root admission/DBus only.
        helper = (SOURCE.parent / 'openrc-call-root').read_text()
        prefix = helper.split('\ntouch "$lock"', 1)[0]
        prefix = prefix.replace('[ "$(id -u)" -eq 0 ]', 'true')
        prefix = prefix.replace('[ -x /usr/bin/mmcli ]', 'true')
        begin = prefix.index('import sys\nimport re\nimport dbus\n')
        finish = prefix.index('\nCALLSTATE', begin)
        probe = ('from importlib.machinery import SourceFileLoader\n'
                 'from pathlib import Path\nimport os\n'
                 'u=SourceFileLoader("limit_usage",os.environ["SCREEN_USAGE_SOURCE"]).load_module()\n'
                 'u.DIRECTORY=Path(os.environ["SCREEN_LOG_DIR"])\n'
                 'u.append("activity-ready")\n')
        prefix = prefix[:begin] + probe + prefix[finish:]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            log = path / 'usage.jsonl'
            log.write_text(' ' * (80 * 1024))
            log.chmod(0o600)
            environment = dict(os.environ, SCREEN_USAGE_SOURCE=str(SOURCE), SCREEN_LOG_DIR=directory)
            idle = subprocess.run(['/bin/sh', '-c', prefix, 'fixture', 'idle-check'],
                                  env=environment, text=True, capture_output=True, timeout=5)
            self.assertEqual(idle.returncode, 0, idle.stderr)
            self.assertGreater(log.stat().st_size, 80 * 1024)
            bounded = subprocess.run(['/bin/sh', '-c', prefix +
                                      '\n/usr/bin/python3 -I -c "import resource; print(resource.getrlimit(resource.RLIMIT_FSIZE)[0])"',
                                      'fixture', 'mutation'], env=environment, text=True,
                                     capture_output=True, check=True, timeout=5)
            self.assertTrue(0 < int(bounded.stdout) <= 128 * 1024)

    def test_missing_wake_is_unknown_preserving_prior_closed_activity(self):
        points = [(0, 'activity-ready'), (0, 'screen-on'), (61.6, 'screen-off'),
                  (214.54, 'screen-on'), (217, 'activity-active'), (324.9, 'activity-idle'),
                  (325.84, 'screen-off'), (510.28, 'suspend-attempt'),
                  (833.86, 'screen-off'), (848.22, 'sample')]
        rows = []
        for when, event in points:
            row = (self.activity(when, event) if event in ('activity-active', 'activity-idle')
                   else self.stamp(when, event))
            if when > 510.28:
                row.update(monotonic_before=when - 313.58, monotonic_after=when - 313.58)
            rows.append(row)
        for group in ('hour', 'day', 'week'):
            result = self.report(rows, 848.22, group)
            self.assertAlmostEqual(self.totals(result, 'screen_on_seconds'), 172.9, places=5)
            self.assertAlmostEqual(self.totals(result, 'active_estimate_seconds'), 107.9, places=5)
            self.assertAlmostEqual(self.totals(result, 'screen_unknown_seconds'), 508.02, places=5)
            self.assertAlmostEqual(self.totals(result, 'active_unknown_seconds'), 508.02, places=5)
            self.assertTrue(any('repeated display-off' in issue for issue in result['issues']))
        clipped = self.report(rows, 848.22, start=self.origin + 600)
        self.assertAlmostEqual(self.totals(clipped, 'screen_unknown_seconds'), 233.86, places=5)
        self.assertEqual(self.totals(clipped, 'screen_on_seconds'), 0)

    def test_suspend_notice_is_query_scoped_and_coalesced_in_actual_cli(self):
        points = [(0, 'screen-off'), (1, 'suspend-attempt'), (2, 'suspend-return'),
                  (3, 'screen-on'), (4, 'screen-off'), (5, 'suspend-attempt'),
                  (6, 'suspend-return'), (7, 'screen-on'), (8, 'screen-off'), (10, 'sample')]
        rows = [self.stamp(t, event, **({'status': 77} if event == 'suspend-return' else {}))
                for t, event in points]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            (path / 'usage.jsonl').write_text(''.join(json.dumps(row) + '\n' for row in rows))
            # The affected query starts after the return, while display evidence is still unknown.
            for start, end, expected_status, expected_unknown in [(8, 10, 0, 0), (2, 2.5, 1, .5), (0, 10, 1, 4)]:
                with self.subTest(start=start, end=end):
                    result = subprocess.run(
                        ['python3', '-I', str(SOURCE), 'time-report', directory,
                         '--from', datetime.fromtimestamp(self.origin + start, self.zone).isoformat(),
                         '--to', datetime.fromtimestamp(self.origin + end, self.zone).isoformat(),
                         '--timezone', str(self.zone), '--group', 'hour'],
                        capture_output=True, text=True, timeout=3)
                    self.assertEqual(result.returncode, expected_status, result.stderr)
                    report = json.loads(result.stdout)
                    self.assertEqual(len(report['issues']), expected_status)
                    self.assertAlmostEqual(self.totals(report, 'screen_unknown_seconds'), expected_unknown)
                    if expected_status:
                        self.assertIn('after suspend attempt', report['issues'][0])
        # This change does not remove existing retained clock warnings outside the query.
        older = [self.stamp(-3, 'sample'), self.stamp(-4, 'sample')] + rows
        report = self.report(older, 10, start=self.origin + 8)
        self.assertEqual(self.totals(report, 'screen_unknown_seconds'), 0)
        self.assertTrue(any('wall clock moved backwards' in issue for issue in report['issues']))
        self.assertFalse(any('after suspend attempt' in issue for issue in report['issues']))

    def test_suspend_attempt_does_not_prove_display_stays_off(self):
        rows = [self.stamp(0, 'screen-off'), self.stamp(10, 'suspend-attempt'),
                self.stamp(20, 'sample')]
        result = self.report(rows, 20)
        self.assertEqual(self.totals(result, 'screen_unknown_seconds'), 10)
        self.assertEqual(self.totals(result, 'active_unknown_seconds'), 10)
        self.assertTrue(any('after suspend attempt' in issue for issue in result['issues']))

    def test_repeated_display_boundary_controls(self):
        cases = [
            ([(0, 'screen-off'), (10, 'screen-off')], 10, 10, True),
            ([(0, 'screen-off'), (3, 'screen-on'), (10, 'screen-off'), (20, 'sample')], 20, 0, False),
            ([(0, 'screen-on'), (3, 'screen-on'), (10, 'sample')], 10, 0, False),
            ([(0, 'screen-off'), (5, 'collector-start'), (10, 'screen-off'), (20, 'sample')], 20, 5, False),
            ([(0, 'screen-off'), (5, 'screen-unknown'), (10, 'screen-off'), (20, 'sample')], 20, 5, False)]
        for points, end, unknown, repeated in cases:
            with self.subTest(points=points):
                result = self.report([self.stamp(t, event) for t, event in points], end)
                self.assertEqual(self.totals(result, 'screen_unknown_seconds'), unknown)
                self.assertEqual(any('repeated display-off' in issue for issue in result['issues']), repeated)
        rows = [self.stamp(0, 'screen-off'), self.stamp(10, 'screen-off', boot_id='next'),
                self.stamp(20, 'sample', boot_id='next')]
        self.assertFalse(any('repeated display-off' in issue for issue in self.report(rows, 20)['issues']))
        rows = [self.stamp(10, 'screen-off'), self.stamp(5, 'screen-off'), self.stamp(15, 'sample')]
        self.assertFalse(any('repeated display-off' in issue for issue in self.report(rows, 15)['issues']))

    def test_suspend_and_boot_do_not_infer_display_on(self):
        rows = [self.stamp(0, 'screen-on'), self.stamp(100, 'sample', monotonic_before=1,
                                                        monotonic_after=1),
                self.stamp(101, 'sample', boot_id='next-boot'),
                self.stamp(110, 'sample', boot_id='next-boot')]
        report = self.report(rows, 110)
        self.assertEqual(self.totals(report, 'screen_on_seconds'), 0)
        self.assertEqual(self.totals(report, 'screen_unknown_seconds'), 110)

    def test_backwards_clock_never_double_counts_local_time(self):
        rows = [self.stamp(0, 'screen-on'), self.stamp(30, 'sample'),
                self.stamp(15, 'screen-on', boottime=60, monotonic_before=60, monotonic_after=60),
                self.stamp(45, 'sample', boottime=90, monotonic_before=90, monotonic_after=90)]
        report = self.report(rows, 45)
        self.assertEqual(self.totals(report, 'screen_observed_seconds'), 30)
        self.assertEqual(self.totals(report, 'screen_unknown_seconds'), 15)

    def test_dst_days_and_repeated_local_hour(self):
        zone = ZoneInfo('America/New_York')
        for day, following, seconds in [('2026-03-08', '2026-03-09', 23 * 3600),
                                         ('2026-11-01', '2026-11-02', 25 * 3600)]:
            with self.subTest(day=day):
                start, end = usage.time_boundary(day, zone), usage.time_boundary(following, zone)
                rows = [{'utc': start + t, 'boot_id': 'dst-boot', 'boottime': t,
                         'monotonic_before': t, 'monotonic_after': t,
                         'event': 'screen-off' if t == 0 else 'sample'}
                        for t in range(0, seconds + 1, 300)]
                with tempfile.TemporaryDirectory() as directory:
                    path = Path(directory)
                    (path / 'usage.jsonl').write_text(''.join(json.dumps(r) + '\n' for r in rows))
                    report = usage.time_report(path, start, end, zone, 'hour')
                self.assertEqual(self.totals(report, 'seconds'), seconds)
                self.assertEqual(self.totals(report, 'screen_unknown_seconds'), 0)
                if seconds == 25 * 3600:
                    self.assertEqual(report['buckets']['2026-11-01 01:00']['seconds'], 7200)
        with self.assertRaises(ValueError):
            usage.time_boundary('2026-11-01T01:30', zone)


if __name__ == '__main__':
    unittest.main()
