import unittest

from android_alsa import bounds, crossing, compare, PERIOD


class AlsaQueueTest(unittest.TestCase):
    def test_full_snapshots_do_not_prove_no_starvation(self):
        rows = [(1, 2, 4224, 0, 3), (100000, 100001, 8448, 4224, 3)]
        self.assertEqual(crossing(bounds(rows), 1056), dict(lower=0, spanUs=100000))

    def test_count_only_previously_submitted_frames(self):
        rows = [(0, 1, 4224, 0, 3), (5, 7, 5280, 1056, 3), (8, 9, 5280, 3168, 3)]
        intervals = bounds(rows)
        self.assertEqual(crossing(intervals, 1056), dict(lower=3168, spanUs=7))
        self.assertEqual(crossing(intervals, 2112), dict(lower=2112, spanUs=4))
        with self.assertRaises(ValueError):
            crossing(intervals, 4224)

    def test_no_alignment_across_reset_or_clock_reversal(self):
        for row in [(2, 3, 4224, 0, 3), (2, 3, 3168, 1056, 3), (0, 2, 5280, 2112, 3)]:
            with self.assertRaises(ValueError):
                bounds([(0, 1, 4224, 1056, 3), row])

    def test_elapsed_bounds_and_shift_at_endpoint(self):
        samples = [(i*22000, i*22000+5, 0, i*PERIOD, 3) for i in range(28)]
        shifts = [dict(block=i*PERIOD, frames=66) for i in (5, 6, 26, 27)]
        result = compare(samples, shifts, 5)
        self.assertEqual(result['extraFrames'], 132)
        self.assertEqual(result['elapsedUs'], [440000-6, 484000+6])
        with self.assertRaises(ValueError):
            compare(samples[:-1], shifts, 5)
