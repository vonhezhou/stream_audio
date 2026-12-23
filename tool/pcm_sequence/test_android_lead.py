import unittest

from android_lead import candidates, classify_range, evaluate


class EarlierPacketTest(unittest.TestCase):
    def test_exclude_full_unit_and_zero_but_keep_endpoints(self):
        edges = [300, 2200]
        self.assertEqual(candidates(edges, 1414), {})
        self.assertEqual(candidates(edges, 1415), {0: [65]})
        self.assertEqual(candidates(edges, 1480), {0: [1]})
        self.assertEqual(candidates(edges, 1481), {})

    def test_do_not_pick_one_short_packet_after_seeing_shift(self):
        edges = [300, 320, 1450, 2200]
        rows = [(1056, 1480, 1480, 40), (2112, 1440, 1440, 0),
                (3168, 1506, 1506, 66), (4224, 1479, 1479, 39)]
        counts, cases = evaluate(edges, rows)
        self.assertEqual(counts['matched'], 1)
        self.assertEqual(counts['partialMultiple'], 2)
        self.assertEqual(counts['steadyCandidate'], 1)
        self.assertEqual(counts['fullCandidate'], 1)
        self.assertEqual(cases[0]['candidates'], {0: [40, 41], 1: [60, 61]})
        self.assertEqual(cases[3]['matched'], [])

    def test_multiple_units_and_invalid_ranges(self):
        counts, _ = evaluate([300, 2200], [(1056, 1546, 1546, 106)])
        self.assertEqual(counts['matched'], 1)
        for row in [(0, 30, 30, 31), (0, 10, 11, 0), (0, 10, 10, -1)]:
            with self.assertRaises(ValueError):
                evaluate([300, 2200], [row])

    def test_all_possible_starts_must_agree(self):
        edges = [300, 2200]
        self.assertEqual(classify_range(edges, 1056, 1479, 1480, 40), {'ambiguous': 1})
        self.assertEqual(classify_range(edges, 1056, 1414, 1415, 0), {'ambiguous': 1})
        self.assertEqual(classify_range(edges, 1056, 1480, 1481, 40)['matched'], 1)
        with self.assertRaises(ValueError):
            classify_range(edges, 1056, 300, 299, 0)
