import unittest

import numpy as np

from decoded_wave import compare


class PairTest(unittest.TestCase):
    def test_rejects_a_single_frame_discontinuity_and_wrong_order(self):
        first, second = np.random.default_rng(42).normal(size=(2, 13000))
        refs = [(first, second)]
        self.assertTrue(compare(np.r_[first, second] * .4, refs)[0]['passed'])
        for signal in (np.r_[first[:-1], second], np.r_[first, 0, second], np.r_[second, first]):
            self.assertFalse(compare(signal, refs)[0]['passed'])

    def test_rejects_missing_second_pair(self):
        a, b, c, d = np.random.default_rng(12).normal(size=(4, 13000))
        rows = compare(np.r_[a, b, a, b], [(a, b), (c, d)])
        self.assertFalse(rows[1]['passed'])
