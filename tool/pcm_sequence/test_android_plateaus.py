import unittest

import numpy as np

from android_plateaus import PERIOD, SPLIT, bounds, matches, seam


class PlateauTest(unittest.TestCase):
    def setUp(self):
        self.values = np.arange(1, PERIOD//8+1)
        self.signal = np.repeat(np.repeat(self.values, 8)[:, None], 2, axis=1)
        self.signal[::8] = -1
        self.signal[1::8] = -1
        self.signal[6::8] = -1
        self.signal[7::8] = -1

    def test_missing_or_repeated_frame_breaks_a_period_even_with_intact_other_copy(self):
        for damaged in (np.delete(self.signal, 91, axis=0),
                        np.insert(self.signal, 91, self.signal[91], axis=0)):
            start = len(damaged)
            self.assertEqual(matches(np.vstack([damaged, self.signal]), self.values),
                             [[start, start]])

    def test_single_channel_single_sample_damage_is_visible_even_at_tail(self):
        self.signal[-3, 1] = 0
        self.assertEqual(matches(self.signal, self.values), [])

    def test_constant_edges_preserve_ambiguity_instead_of_inventing_a_shift(self):
        self.signal[6::8] = self.signal[5::8]
        data = np.vstack([self.signal, self.signal, [[0, 0]]])
        self.assertEqual(matches(data, self.values), [[0, 1], [PERIOD, PERIOD+1]])
        self.assertEqual(bounds([[0, 1], [PERIOD, PERIOD+1], [2*PERIOD+66]*2]),
                         [(PERIOD, -1, 1), (2*PERIOD, 65, 66)])

    def test_third_copy_is_not_silently_discarded(self):
        self.assertEqual(matches(np.tile(self.signal, (3, 1)), self.values),
                         [[i*PERIOD]*2 for i in range(3)])

    def test_seam_checks_both_channels_and_every_origin(self):
        values = np.arange(3000) + 10
        data = np.repeat(np.repeat(values, 8)[:, None], 2, axis=1)
        groups = [[i, i+1] for i in range(0, len(data), PERIOD)]
        self.assertTrue(all(row['monotone'] for row in seam(data, groups, values)))
        data[SPLIT-1, 1] = 0
        rows = seam(data, groups, values)
        self.assertEqual([r['stereoEqual'] for r in rows], [False, False])
        self.assertEqual([r['monotone'] for r in rows], [False, False])
