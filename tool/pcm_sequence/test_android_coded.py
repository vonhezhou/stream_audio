import unittest

import numpy as np

from android_coded import PERIOD, periods


class CodedPeriodTest(unittest.TestCase):
    def test_shift_before_seam_and_short_tail(self):
        ref = np.random.default_rng(33).normal(size=4*PERIOD+9)
        signal = np.insert(ref, PERIOD, np.zeros(66))
        result = periods(np.column_stack((signal, signal)), ref)
        self.assertEqual(result['fullPeriods'], 4)
        self.assertEqual(result['uncertain'], [])
        change, = result['changes']
        self.assertEqual((change['block'], change['delta']), (PERIOD, 66))
        self.assertFalse(change['signature']['matched'])

    def test_never_bridge_missing_or_disagreeing_channels(self):
        ref = np.random.default_rng(34).normal(size=4*PERIOD)
        left = np.insert(ref, PERIOD, np.zeros(66))
        for right in (np.insert(ref, 2*PERIOD, np.zeros(66)), left.copy()):
            if np.array_equal(left, right):
                right[PERIOD+66:2*PERIOD+66] = 0
            result = periods(np.column_stack((left, right)), ref)
            self.assertEqual([u['block'] for u in result['uncertain']], [PERIOD])
            self.assertEqual(result['changes'], [])
