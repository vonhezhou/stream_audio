import unittest
from pathlib import Path

from converter_quiet import LIMIT, TOL, analyze, intervals


class ConverterQuietTest(unittest.TestCase):
    def test_clip_to_common_coverage_and_split_at_any_marker(self):
        times = {0: [0, 3, 12], 200: [2, 3, 8, 17], 650: [1, 3, 10]}
        self.assertEqual(intervals(times), [(2, 3), (3, 8), (8, 10)])
        with self.assertRaises(ValueError):
            intervals({**times, 650: [15, 16]})
        with self.assertRaises(ValueError):
            intervals({**times, 0: [3, 2, 12]})

    def test_reference_empty_times_and_shifted_controls(self):
        data = analyze(Path(__file__).parent/'results/2026-12-21/converter-clock')
        self.assertFalse(data['wake']['overCapacity'])
        reference, = data['timing']['overCapacity']
        for run in reference['runs'].values():
            offset, = run['emptyAfterStartUs']
            self.assertTrue(TOL <= offset <= reference['spanUs']-TOL)
        historical = data['historical']
        self.assertLess(historical['controlMaxUs'], LIMIT)
        self.assertGreater(historical['alignedControlUs']-2*TOL, LIMIT)
        # 单凭超过容量会误收平移的正常间隔，比较两组时四个端点都须计入误差。
        spans = historical['overCapacity']
        self.assertEqual(len(spans), 4)
        self.assertEqual([r['spanUs'] for r in spans if r['excessOverAlignedUs'] > 0],
                         [855774])
        self.assertTrue(all(r['nearbyReports'] for s in spans for r in s['runs'].values()))
