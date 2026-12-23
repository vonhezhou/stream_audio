import unittest

import numpy as np

from android_wave import reference
from period_overlap import cross_check, overlap, tail


class PeriodOverlapTest(unittest.TestCase):
    def test_mixed_channel_and_single_copy_are_distinct(self):
        x = reference()
        boundary, width = 2112, 183
        joined = np.r_[x[:boundary], x[boundary+width:]]
        mixed = joined.copy()
        mixed[boundary-width:boundary] += x[boundary:boundary+width]
        left, right = overlap(np.column_stack((mixed, joined)), boundary, 0, -width)['channels']
        for row in (left, right):
            self.assertEqual((row['before'], row['after']), (1, 1))
        self.assertEqual(left['summed'], 1)
        self.assertLess(max(left['earlierOnly'], left['laterOnly']), 0.95)
        self.assertEqual(right['earlierOnly'], 1)
        self.assertLess(right['summed'], 0.95)

    def test_second_copy_with_gap_is_checked_without_gain_fitting(self):
        x = reference()
        boundary, width = 2112, 183
        first = np.r_[x[:boundary], x[boundary+width:]]
        first[boundary-width:boundary] += x[boundary:boundary+width]
        other = np.r_[x[:boundary], np.zeros(43), x[boundary:]]
        signal = np.r_[np.zeros(300), first, np.zeros(4800), other, np.zeros(300)]
        data = np.column_stack((signal, signal))
        check = cross_check(data, boundary, 300, 300-width)['channels'][0]['secondCopy']
        self.assertEqual(check['offsets'][1] - check['offsets'][0], 43)
        self.assertEqual(check['relativeError'], 0)
        data[-len(other)-300:-300] *= 2
        check = cross_check(data, boundary, 300, 300-width)['channels'][0]['secondCopy']
        self.assertEqual(check['summed'], 1)
        self.assertEqual(check['relativeError'], 1)

    def test_missing_tail_requires_usable_anchor(self):
        x = reference()
        raw = np.column_stack((x, x))
        report = tail(raw[:-1435], 0)
        self.assertEqual(report['missingFrames'], 1435)
        self.assertEqual(report['final128'], [1, 1])
        for data in (raw[:127], raw):
            with self.assertRaises(ValueError):
                tail(data, 0)
        with self.assertRaises(ValueError):
            overlap(raw, 2112, 0, 66)
