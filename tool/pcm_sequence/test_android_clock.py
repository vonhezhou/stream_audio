import unittest

from android_clock import causal, offset, relative


class AndroidClockTest(unittest.TestCase):
    def test_asymmetric_delays_and_rounding(self):
        limits = offset([(100, 10, 118), (123, 30, 125)], 11, 29)
        self.assertEqual(limits, (92, 96))
        self.assertEqual(relative(113, (15, 18), limits), (-1, 7))

    def test_reject_incompatible_clocks_or_no_bracket(self):
        for pings in ([], [(101, 12, 103), (123, 30, 125)],
                      [(101, 10, 103), (142, 30, 145)],
                      [(101, 10, 124), (121, 30, 125)]):
            with self.assertRaises(ValueError):
                offset(pings, 11, 29)

    def test_causal_bracket_does_not_assume_constant_offset(self):
        pings = [(101, 10, 103), (112, 18, 115), (142, 30, 145)]
        self.assertEqual(causal(146, (18, 24), pings), (0, 46))
        self.assertEqual(causal(108, (19, 24), pings), (-38, -3))
        with self.assertRaises(ValueError):
            causal(108, (19, 31), pings)
