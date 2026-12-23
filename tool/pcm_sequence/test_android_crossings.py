import unittest

from android_crossings import alignment, check_periods, classify, clusters, common_offsets, drift, variation, PERIOD


class CursorIntervalsTest(unittest.TestCase):
    def test_attribute_long_and_short_intervals_to_correct_side(self):
        samples = []
        for i, stamp in enumerate([100, 22100, 46100, 66100], 1):
            samples.extend([(stamp-1, stamp-1, 0, (i-1)*PERIOD, 3),
                            (stamp+1, stamp+1, 0, i*PERIOD, 3)])
        self.assertEqual(classify(samples, 2*PERIOD, 97),
                         dict(beforeUncertain=1, afterLong=1, nextShort=1,
                              longThenShort=1, allBelowShift=1))
        self.assertNotIn('allBelowShift', classify(samples, 2*PERIOD, 96))

    def test_sparse_status_cannot_prove_delay_or_recovery(self):
        samples = [(0, 1, 0, 0, 3), (88000, 88001, 0, 4*PERIOD, 3)]
        self.assertEqual(classify(samples, 2*PERIOD, 66),
                         dict(beforeUncertain=1, afterUncertain=1, nextUncertain=1))
        with self.assertRaises(ValueError):
            classify(samples, 3*PERIOD, 0)

    def test_cluster_uses_outer_bounds_and_stops_at_gaps(self):
        samples = []
        for i in range(9):
            t = i*22000
            samples.extend([(t-10, t-10, 0, (i-1)*PERIOD, 3),
                            (t+10, t+10, 0, i*PERIOD, 3)])
        rows = [(i*PERIOD, 0, 0, d) for i, d in [(2, 1), (3, 2), (4, 0), (5, 1), (7, 1)]]
        group, = clusters(samples, rows)
        self.assertEqual(group['extra'], 3)
        self.assertEqual(group['elapsedUs'], [[43979, 44021]]*3)
        self.assertTrue(group['below'])

    def test_far_alignment_and_exact_equality_prevent_exclusion(self):
        samples = []
        for i, t in enumerate([0, 22000, 44000, 66000, 88000, 110999], 1):
            samples.extend([(t, t, 0, (i-1)*PERIOD, 3), (t, t, 0, i*PERIOD, 3)])
        self.assertEqual(alignment(samples, 2*PERIOD, 3*PERIOD, 48),
                         dict(firstK=-1, lastK=3, maxUs=23000, possibleK=[3]))
        self.assertEqual(alignment(samples, 2*PERIOD, 3*PERIOD, 49)['possibleK'], [])

    def test_skipped_periods_keep_full_uncertainty_and_reject_off_grid(self):
        samples = [(0, 5, 0, 0, 3), (44000, 44001, 0, 2*PERIOD, 3)]
        self.assertEqual(alignment(samples, PERIOD, 2*PERIOD, 66)['maxUs'], 44002)
        with self.assertRaises(ValueError):
            alignment(samples, PERIOD, 3*PERIOD, 0)
        with self.assertRaises(ValueError):
            alignment(samples + [(45000, 45001, 0, 2*PERIOD+1, 3)], PERIOD, 2*PERIOD, 0)

    def test_shared_alignment_requires_same_offset_across_windows(self):
        def window(extra, offsets):
            return dict(extra=extra, alignment=dict(possibleK=offsets))
        a, b = window(1, [-2, 3]), window(1, [2, 3])
        control = window(0, [0])
        self.assertIsNone(common_offsets([control]))
        self.assertEqual(common_offsets([a, b, control]), [3])
        self.assertEqual(common_offsets([a, b, window(1, [-2, 2])]), [])

    def test_period_check_keeps_only_offsets_covering_each_shift(self):
        samples = []
        for i, t in enumerate([0, 23000, 46000, 68000], 1):
            samples.extend([(t, t, 0, (i-1)*PERIOD, 3), (t, t, 0, i*PERIOD, 3)])
        rows = [(2*PERIOD, 0, 0, 48), (3*PERIOD, 0, 0, 48)]
        self.assertEqual(check_periods(samples, rows, [0, 1]), dict(
            remaining=[0], rejected=[dict(k=1, block=3*PERIOD, delta=48, upperUs=22001)]))

    def test_variation_includes_interior_excursion_and_sampling_uncertainty(self):
        points = [(0, 0), (1, 48), (2, 96)]
        self.assertEqual(variation(points, {0: (0, 100), 1: (500, 600), 2: (2000, 2100)}),
                         19200)
        self.assertEqual(variation(points, {0: (0, 100), 1: (500, 1000), 2: (2000, 2100)}),
                         0)

    def test_drift_isolates_copies_and_includes_first_shift(self):
        samples = []
        for i in range(1, 56):
            t = i*22000
            samples.extend([(t, t, 0, (i-1)*PERIOD, 3), (t, t, 0, i*PERIOD, 3)])
        rows = [(i*PERIOD, 0, 0, 48 if i in (6, 53) else 0)
                for i in (*range(6, 27), *range(33, 54))]
        self.assertEqual(drift(samples, rows), dict(
            minFrames=47.952, controlFrames=0, pairedMinDifference=47.952,
            pairedMaxDifference=47.952))
        with self.assertRaises(ValueError):
            drift(samples, rows[:-1])
