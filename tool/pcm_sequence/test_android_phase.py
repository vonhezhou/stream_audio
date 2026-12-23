import unittest

import numpy as np

from android_phase import PERIOD, edges, errors


class PhaseTest(unittest.TestCase):
    def setUp(self):
        self.levels = np.tile([-100, 100], PERIOD//16)

    def sample(self, start, late=0):
        # 交替升降，边缘平滑度按 160 帧周期变化。late 在生成样本之后插入。
        x = np.repeat(self.levels, 8)
        indices = np.arange(8, PERIOD, 8)
        fraction = .2 + .1*np.cos((indices+start)*2*np.pi*147/160)
        x[indices-1] += np.rint(np.diff(self.levels)*fraction).astype(int)
        x[indices] -= np.rint(np.diff(self.levels)*fraction).astype(int)
        return np.repeat(np.r_[np.zeros(start+late), x][:, None], 2, axis=1)

    def test_early_and_late_insertion_reverse_the_preference(self):
        previous = edges(self.sample(0), 0, self.levels, 30)
        for n in (3, 12, 66):
            early = edges(self.sample(PERIOD+n), PERIOD+n, self.levels, 30)
            late = edges(self.sample(PERIOD, n), PERIOD+n, self.levels, 30)
            a, b = errors(previous, early, n)
            self.assertLess(a, b)
            a, b = errors(previous, late, n)
            self.assertGreater(a, b)
            intact = edges(self.sample(PERIOD), PERIOD, self.levels, 30)
            self.assertEqual([a, b], errors(previous, intact, n, inserted=True))

    def test_indistinguishable_shift_is_a_tie(self):
        sample = edges(self.sample(0), 0, self.levels, 30)
        a, b = errors(sample, sample, 160)
        self.assertEqual(a, b)

    def test_incomplete_or_damaged_reference_rejected(self):
        raw = self.sample(0)
        few = edges(raw, 0, self.levels[:20], 30)
        with self.assertRaisesRegex(ValueError, 'coverage'):
            errors(few, few, 66)
        raw[7, 1] += 1
        with self.assertRaisesRegex(ValueError, 'Stereo'):
            edges(raw, 0, self.levels, 30)
