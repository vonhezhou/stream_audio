import unittest

from android_partial import classify, subdivisions


class PartialFillTest(unittest.TestCase):
    def test_double_packet_needs_a_common_phase_across_packets(self):
        self.assertEqual(subdivisions([1115]), {0: [557, 558]})
        self.assertEqual(subdivisions([1115, 1115]), {0: [558], 1: [557]})
        # 两个连续 1114 无共同相位，下一段仍可独立计算。
        self.assertEqual(subdivisions([1114, 1114, 80, 1114]), {3: [557]})

    def test_ambiguous_midpoint_cannot_be_selected_from_the_audio(self):
        self.assertEqual(classify([1115], subdivisions([1115]), 623, 35), 'ambiguous')
        self.assertEqual(classify([1115, 2230], subdivisions([1115, 1115]), 623, 35), 'other')
        self.assertEqual(classify([1115, 2230], subdivisions([1115, 1115]), 624, 35), 'match')

    def test_same_start_does_not_imply_a_partial_shift(self):
        edges, starts = [557], subdivisions([557])
        self.assertEqual(classify(edges, starts, 2, 0), 'other')
        self.assertEqual(classify(edges, starts, 68, 66), 'other')
        self.assertEqual(classify(edges, starts, 66, 64), 'match')
        self.assertEqual(classify(edges, starts, 132, 130), 'match')

    def test_crossing_packet_edge_does_not_reset_start_position(self):
        edges, starts = [557, 1114], subdivisions([557, 557])
        self.assertEqual(classify(edges, starts, 557, 21), 'away')
        self.assertEqual(classify(edges, starts, 558, 22), 'away')
        self.assertEqual(classify(edges, starts, 623, 65), 'match')
        self.assertEqual(classify(edges, starts, 623, 66), 'away')
        self.assertEqual(classify(edges, starts, 623, 0), 'away')
        self.assertEqual(classify([500], subdivisions([500]), 66, 35), 'outside')
        with self.assertRaises(ValueError):
            classify(edges, starts, 1114, 21)
