import unittest
from pathlib import Path

from converter_drift import CYCLE, MODES, TOL, analyze, clusters, compare, window


class DriftTest(unittest.TestCase):
    def setUp(self):
        self.t = 6*CYCLE
        self.times = [i*CYCLE for i in range(14)]
        self.late = [t + (180000 if t >= self.t else 0) for t in self.times]

    def test_one_delayed_marker_does_not_establish_persistent_lag(self):
        transient = self.times.copy()
        transient[6] += 220000
        row = window({'mp3Start': transient, 'aacStart': self.late}, self.t, self.t)
        self.assertEqual(row['driftUs'], dict(mp3Start=0, aacStart=180000))
        self.assertEqual(row['floorUs'], -2*TOL)

    def test_delay_must_be_shared_by_every_process_and_exceed_clock_uncertainty(self):
        series = {ms: {'aacNotice': self.late} for ms in MODES}
        self.assertEqual(compare(series, self.t, self.t)['allFloorUs'], 180000-2*TOL)
        series[200] = {'aacNotice': self.times}
        self.assertLess(compare(series, self.t, self.t)['allFloorUs'], 0)

    def test_startup_and_missing_tail_do_not_substitute_shorter_anchors(self):
        for t in [2*CYCLE, 12*CYCLE]:
            self.assertIsNone(window({'mp3Start': self.times}, t, t))

    def test_close_reports_share_one_window(self):
        self.assertEqual(clusters([1, 3000000, 6000000, 12000000]),
                         [[1, 3000000, 6000000], [12000000]])

    def test_archives_distinguish_injected_stalls_from_shared_delay(self):
        data = analyze(Path(__file__).parent/'results/2026-12-21/converter-clock')
        for key, count in [('timing', 8), ('wake', 20)]:
            run = data[key]
            self.assertEqual(len(run['unbounded']), 1)
            self.assertEqual(run['withStall']['count'], count)
            self.assertEqual(run['withStall']['positive'], 0)
            self.assertEqual(run['targetPositive'], len(run['reports']))
        outside = [r for key in ('timing', 'wake') for r in data[key]['reports']
                   if not r['plannedOverlap']]
        self.assertEqual([r['gapUs'] for r in outside], [[546088575]])
        self.assertGreater(outside[0]['allFloorUs'], 100000)
        history = data['historical']
        self.assertEqual(history['controls']['positive'], 0)
        self.assertGreater(history['controls']['count'], 400)
        self.assertEqual(history['summary']['positive'], 8)
