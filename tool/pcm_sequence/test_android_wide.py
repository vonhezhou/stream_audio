import unittest

import numpy as np

from android_wave import reference
from android_wide import PERIOD, fixed_scores


class WideWindowTest(unittest.TestCase):
    def test_prefix_and_in_window_displacements_use_source_coordinates(self):
        source = reference()
        data = np.repeat(source[:, None], 2, axis=1)
        for block, frames in [(7*PERIOD, 66), (2*PERIOD, 16)]:
            data = np.insert(data, [block]*frames, 0, axis=0)
        prefix = [(2*PERIOD, 16)]
        self.assertLess(min(fixed_scores(data, source, 0, prefix)), .95)
        shifts = prefix + [(7*PERIOD, 66)]
        self.assertEqual(fixed_scores(data, source, 0, shifts), [1., 1.])
        # 即使左声道完全匹配，右声道后窗缺失仍须显示。
        data[12081:12321, 1] = 0
        self.assertGreater(fixed_scores(data, source, 0, shifts)[1], .95)
        tiles = fixed_scores(data, source, 0, shifts, 240)
        self.assertEqual(tiles[25], 0.)
        self.assertEqual(tiles.count(1.), 49)

    def test_rejects_truncation_and_out_of_order_or_nonperiod_shifts(self):
        source = reference()
        data = np.repeat(source[:, None], 2, axis=1)
        with self.assertRaises(ValueError):
            fixed_scores(data[:18000], source, 0, [(7*PERIOD, 66)])
        for shifts in ([(11999, 1)], [(PERIOD, -1)], [(2*PERIOD, 1), (PERIOD, 1)]):
            with self.assertRaises(ValueError):
                fixed_scores(data, source, 0, shifts)
