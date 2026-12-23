import unittest

import numpy as np

from period_trace import compare, reference, trace


class PeriodTraceTest(unittest.TestCase):
    def test_distinct_leading_silence_and_shared_vs_local_shift(self):
        x = reference()
        samples = np.r_[np.zeros(4800), x, np.zeros(4800), x, np.zeros(4800)]
        shifted = np.insert(samples, 9 * 1056, np.zeros(66))
        original = np.column_stack((samples, samples))
        both = np.column_stack((shifted, shifted))
        later = np.pad(both, ((577, 0), (0, 0)))
        result = compare(both, later, 1056)
        self.assertTrue(result['sameChanges'])
        self.assertEqual(result['captures'][0]['changes'],
                         [dict(previousBlock=8448, block=9504, delta=66)])
        self.assertFalse(compare(original, both, 1056)['sameChanges'])

    def test_incomplete_signal_cannot_be_classified_as_agreement(self):
        with self.assertRaises(ValueError):
            trace(np.r_[reference(), np.zeros(48000)], 1056)
