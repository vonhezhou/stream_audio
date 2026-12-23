import unittest

from android_modes import grid_runs


class GridRunTest(unittest.TestCase):
    def test_packet_reordering_preserves_total_but_breaks_phase(self):
        points = [i*512*160//147 for i in range(148)]
        sizes = [b-a for a, b in zip(points, points[1:])]
        self.assertEqual(grid_runs(sizes), [dict(packets=147, span147=146)])
        self.assertGreaterEqual(grid_runs(sorted(sizes))[0]['span147'], 147)

    def test_double_period_and_unrelated_packet_split(self):
        runs = grid_runs([66, 1114, 558, 400, 1115, 557])
        self.assertEqual(runs, [dict(packets=2, span147=106), dict(packets=2, span147=65)])
        self.assertEqual(grid_runs([66, 480, 512]), [])
