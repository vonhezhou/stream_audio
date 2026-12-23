import unittest

import numpy as np

from android_edges import PERIOD, envelope, inspect, spacing, transitions
from android_plateaus import matches


class EdgeTest(unittest.TestCase):
    def setUp(self):
        self.levels = np.array([-80, 80, 80, -80])
        self.raw = np.repeat(np.repeat(self.levels, 8)[:, None], 2, axis=1)

    def test_damage_invisible_to_core_matching(self):
        for index, channels in [(6, 1), (7, slice(None)), (16, slice(None))]:
            damaged = self.raw.copy()
            damaged[index, channels] = -90
            self.assertEqual(matches(damaged, self.levels), [[0, 0]])
            with self.assertRaises(ValueError):
                transitions(damaged, self.levels)

    def test_leading_or_delayed_edge_has_signed_centroid_for_both_directions(self):
        for delay in (-1, 1):
            shifted = np.roll(self.raw, delay, axis=0)
            np.testing.assert_array_equal(transitions(shifted, self.levels), [delay, delay])

    def test_common_fractional_delay_cancels_but_uncertain_gap_is_retained(self):
        previous = (0.25, 0.375)
        start = PERIOD+66
        self.assertEqual(spacing(previous, (start+0.25, start+0.375))['nearest'], 66)
        self.assertIsNone(spacing(previous, (start+0.25, start+0.75))['nearest'])

    def test_gap_and_missing_frame_are_not_absorbed_into_edge_phase(self):
        levels = np.tile(self.levels, PERIOD//16)
        raw = np.tile(self.raw, (PERIOD//16, 1))
        for delta in [-1, 1]:
            changed = np.concatenate((raw[:PERIOD+delta], raw[PERIOD:]))
            result = inspect(changed, levels, [(0, 0), (PERIOD+delta, PERIOD+delta)])
            self.assertEqual(result['gaps'][0]['nearest'], delta)

    def test_envelope_requires_a_core_and_rejects_ringing_or_outlier(self):
        x = np.repeat(np.array([80, 80, 55, 20, -2, 1, 2, -8, -25, -40, -40])[:, None],
                      2, axis=1)
        self.assertTrue(envelope(x))
        self.assertIsNone(envelope(x[:-1]))
        for index, value in [(3, -5), (5, 3), (8, -6)]:
            bad = x.copy()
            bad[index, 1] = value
            self.assertFalse(envelope(bad))

    def test_contiguous_join_checked_even_when_each_period_is_intact(self):
        levels = np.tile(self.levels, PERIOD//16)
        raw = np.tile(self.raw, (PERIOD//16, 1))
        raw[PERIOD-1, 0] += 1
        with self.assertRaisesRegex(ValueError, 'Stereo mismatch'):
            inspect(raw, levels, [(0, 0), (PERIOD, PERIOD)])
