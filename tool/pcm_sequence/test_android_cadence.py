import unittest

from android_cadence import neighborhood


class CadenceTest(unittest.TestCase):
    def test_measure_interval_ending_at_edge_not_after_it(self):
        packets = [(10000, 500), (22005, 510), (32000, 480)]
        result = neighborhood([500, 1010, 1490], packets, 1011, 1012)
        self.assertEqual(result['offsets'], [1, 2])
        self.assertTrue(result['certain'])
        self.assertEqual(result['residual'], 66.24)

    def test_adjacent_candidates_never_force_a_classification(self):
        edges = [500, 1010, 1490]
        packets = [(10000, 500), (20000, 510), (30000, 480)]
        for low in [1009, 1012]:
            result = neighborhood(edges, packets, low, low+1)
            self.assertFalse(result['certain'])
            self.assertEqual(result['residual'], -30)
        self.assertIsNone(neighborhood(edges, packets, 1013, 1014))

    def test_no_inference_across_standby_or_ambiguous_short_packets(self):
        for edges, packets, start in [
            ([500], [(10000, 500)], 500),
            ([500, 980], [(10000, 500), (2010000, 480)], 981),
            ([500, 501, 502], [(10, 500), (20, 1), (30, 1)], 502),
        ]:
            with self.assertRaises(ValueError):
                neighborhood(edges, packets, start, start)


if __name__ == '__main__':
    unittest.main()
