import unittest

import numpy as np

from pulse_signal import FRAMES, Timeline


class SignalTest(unittest.TestCase):
    def setUp(self):
        samples = np.random.default_rng(48000).integers(-2000, 2000, 3*FRAMES, dtype=np.int32)
        samples[:8] = [0, 0, 1, -2, 0, 8, 15, 100]
        self.check = Timeline(samples, 6)
        self.stereo = np.repeat(np.tile(samples, 2)[:, None], 2, axis=1)

    def test_split_start_and_quantization(self):
        self.check.add(np.zeros((2048, 2), dtype=np.int32))
        self.check.add(self.stereo[:5])
        self.check.add(self.stereo[5:FRAMES]+1)
        self.check.add(self.stereo[FRAMES:]-1)
        self.assertEqual(self.check.report()['start'], 2048)
        self.assertTrue(self.check.report()['passed'])
        self.check.add(np.array([[0, 1]]))
        self.assertFalse(self.check.report()['passed'])

    def test_one_channel_shift_at_seam_cannot_realign(self):
        right = self.stereo[FRAMES:, 1]
        right[:] = np.roll(right, 1)
        self.check.add(self.stereo[:FRAMES])
        self.check.add(self.stereo[FRAMES:])
        self.assertFalse(self.check.report()['passed'])
        self.assertEqual(self.check.first['frame'], FRAMES)
        self.assertEqual(self.check.first['channel'], 1)
        self.assertEqual(self.check.bad[0], 0)

    def test_missing_final_frame_and_unexpected_prefix(self):
        self.check.add(self.stereo[:-1])
        self.assertFalse(self.check.report()['passed'])
        with self.assertRaises(ValueError):
            Timeline(self.check.ref, 6).add(np.vstack(([1, 0], self.stereo)))
