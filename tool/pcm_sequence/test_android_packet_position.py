import unittest

from android_packet_position import half, summarize


class PacketPositionTest(unittest.TestCase):
    def test_boundary_belongs_to_next_packet_even_for_odd_sizes(self):
        edges = [5, 11]
        self.assertEqual(half(edges, 0, 2), 'first')
        self.assertEqual(half(edges, 3, 4), 'second')
        self.assertEqual(half(edges, 5, 7), 'first')
        self.assertEqual(half(edges, 8, 10), 'second')
        self.assertEqual(half(edges, 2, 3), 'uncertain')
        self.assertEqual(half(edges, 4, 5), 'uncertain')
        self.assertEqual(half(edges, 1, 6), 'uncertain')

    def test_shift_crossing_packet_and_one_in_second_half(self):
        result = summarize([10, 20, 30], [(5, 10, 10, 2), (10, 16, 16, 1), (15, 21, 21, 0)])
        self.assertEqual(result['counts']['before_second'], 2)
        self.assertEqual(result['counts']['shift_first'], 1)
        self.assertEqual(result['counts']['shift_second'], 1)
        self.assertEqual(result['counts']['steady_first'], 1)
        self.assertEqual(result['cases'][0]['first'], (1, 0, 10))

    def test_invalid_alignment_is_not_silently_wrapped(self):
        for row in [(5, 1, 1, 2), (5, 19, 20, 0), (5, 8, 7, 0), (5, 9, 9, None)]:
            with self.assertRaises(ValueError):
                summarize([10, 20], [row])
