import unittest
from pathlib import Path

from scheduler_overlap import activity_points, common_intervals, inside
from sequence_timing import read_trace
from task_paging import bracket, report, validate


class PagingTest(unittest.TestCase):
    rows = [dict(startUs=t, endUs=t+5, faults=n) for t, n in
            [(10, 4), (20, 6), (50, 8), (60, 9)]]
    keys = ['faults']

    def test_reads_straddling_timer_endpoints_do_not_narrow_counter_bounds(self):
        validate(self.rows, self.keys)
        result = bracket(self.rows, self.keys, 21, 51)
        self.assertEqual(result, dict(startUs=10, endUs=65, counts=dict(faults=5)))
        result = bracket(self.rows, self.keys, 25, 50)
        self.assertEqual(result, dict(startUs=20, endUs=55, counts=dict(faults=2)))

    def test_incomplete_coverage_is_not_zero(self):
        for start, end in ((10, 30), (40, 70)):
            self.assertIsNone(bracket(self.rows, self.keys, start, end))

    def test_counter_reset_and_overlapping_reads_are_invalid(self):
        for change in (dict(faults=1), dict(startUs=52)):
            with self.assertRaisesRegex(ValueError, 'Regressing'):
                validate(self.rows[:-1] + [dict(self.rows[-1], **change)], self.keys)

    def test_real_parallel_delays_and_timer_activity(self):
        root = Path(__file__).parent/'results/2026-12-23/task-paging-long'
        data = report(root)
        self.assertGreater(data['host']['counts']['Swapins'], 0)
        timers = []
        activity = {}
        for mode, run in data['runs'].items():
            self.assertEqual(run['summary']['terminal'], 'drained')
            self.assertEqual(run['summary']['counts']['pageins'], 0)
            self.assertEqual(run['outsideGaps'], [])
            delayed = run['delays']
            injected = [w for w in delayed if w['stallOverlapUs']]
            self.assertEqual(len(injected), 36 if mode else 0)
            self.assertTrue(all(len(w['gapStartsUs']) == int(mode == 650) for w in injected))
            events, lines = read_trace(root/'parallel'/str(mode))
            activity[mode] = activity_points(events, lines)
            pcms = [tuple(map(int, line.split()[2:])) for line in lines
                    if line.startswith('PCM_DELAY pcm ')]
            if mode == 650:
                self.assertFalse(pcms)
                self.assertEqual(len(delayed), len(injected))
                continue
            extra, = [w for w in delayed if not w['stallOverlapUs']]
            self.assertEqual(extra['taskPaging']['faults'], 0)
            self.assertGreater(extra['taskBracket']['counts']['faults'], 0)
            self.assertEqual(extra['hostBracket']['counts']['Swapins'], 0)
            timers.extend([pcms, [(extra['startUs'], extra['endUs'])]])
        (begin, end), = common_intervals(timers)
        self.assertEqual(end-begin, 104748)
        self.assertTrue(inside(activity[200], begin, end)['dart'])
        self.assertTrue(inside(activity[650], begin, end)['decoder'])
