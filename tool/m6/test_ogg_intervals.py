import unittest

from ogg_intervals import intervals


class OggIntervalsTest(unittest.TestCase):
    lines = ['PCM_BLOCK mp3 0 36864 1 2 3', 'PCM_BLOCK adts 0 36864 2 4 8',
             'PCM_BLOCK oggOpus 0 1024 5 9 10', 'PCM_BLOCK oggOpus 1024 2048 12 13 16',
             'PCM_BLOCK oggOpus 3072 33792 20 22 23']

    def test_prefetch_and_incomplete_successor_are_excluded(self):
        result = intervals(self.lines + ['PCM_BLOCK mp3 0 10 21 23 24'], 3)
        self.assertEqual(result['last'], dict(segment=3, blocks=3, firstBytes=1024, bytes=36864,
                                              toReadyUs=6, toMainUs=3, toReadUs=4,
                                              spanUs=13, maxIntervalUs=7))

    def test_reject_partial_or_overlapping_handoffs(self):
        for tail in ([], ['PCM_BLOCK oggOpus 3072 33792 14 22 23']):
            with self.assertRaises(ValueError):
                intervals(self.lines[:-1] + tail, 3)
