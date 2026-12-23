import unittest
from pathlib import Path

from converter_spans import analyze, intersections


class ConverterSpansTest(unittest.TestCase):
    def test_overlapping_successor_does_not_split_previous_file(self):
        intervals = [(0, 0, 1, 100), (20, 200, 1, 120), (20, 650, 1, 90),
                     (35, 200, 2, 65), (45, 0, 2, 55)]
        self.assertEqual(list(intersections(intervals, 5)), [
            (25, 85, (1, 1, 1)), (40, 60, (1, 2, 1))])

    def test_touching_after_clock_tolerance_is_not_an_overlap(self):
        intervals = [(0, 0, 1, 50), (40, 200, 1, 100), (0, 650, 1, 100)]
        self.assertEqual(list(intersections(intervals, 5)), [])

    def test_archive_report_delivery_is_stricter_than_same_file(self):
        root = Path(__file__).parent/'results/2026-12-21/converter-clock'
        data = analyze(root)
        history = data['historical']
        self.assertEqual(history['allReported'], 4)
        self.assertEqual(history['allDeliveredInside'], 1)
        match, = [r for r in history['selected'] if r['allDeliveredInside']]
        self.assertEqual(match['segments'], (1313, 1315, 1309))
        self.assertEqual(match['lowerUs'], 916753)
        self.assertTrue(all(not g['marked'] for group in match['reports'] for g in group))
        early, = [r for r in history['selected'] if r['startup']]
        self.assertFalse(any(early['reports']))
        self.assertEqual(sum(data[k]['referenceReports'] for k in ('timing', 'wake')), 33)
        tight = analyze(root, 1000)
        self.assertEqual(tight['historical']['allDeliveredInside'], 2)
        self.assertEqual(sum(tight[k]['verifiedInside'] for k in ('timing', 'wake')), 9)
        self.assertGreater(tight['timing']['emptyBeforeAtLeastOneMatch'], 0)
