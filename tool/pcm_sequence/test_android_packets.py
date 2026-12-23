import unittest

import numpy as np

from android_packets import classify, compare_copies, packet_index
from test_virtio_template import marker
from virtio_template import learn


class AndroidPacketsTest(unittest.TestCase):
    def test_rounded_prefix_and_shared_boundaries(self):
        edges, prefix = packet_index(['10 65', '20 67', '38 700', '50 300'], 1132)
        self.assertEqual(prefix, dict(shortPackets=2, shortFrames=132, firstRegularPacketUs=28))
        aligned = classify(edges, 65, 67)
        self.assertTrue(aligned['startsOnEdge'] and aligned['endsOnEdge'])
        self.assertEqual(aligned['inside'], 0)
        straddling = classify(edges, 767, 66)
        self.assertEqual(straddling['inside'], 1)
        self.assertEqual(straddling['framesSincePreviousEdge'], 1)
        self.assertFalse(straddling['endsOnEdge'] or straddling['startsOnEdge'])
        self.assertEqual(classify(edges, 140, 66)['inside'], 0)

    def test_reverse_playback_uses_other_source_period_with_prior_shift(self):
        raw = np.zeros((256, 2), dtype='<i2')
        raw[8:40] = marker(48)[-32:]
        template = learn([marker(48)])
        shifts = [dict(block=8, start=8, frames=32, playback='split')]
        trace = dict(initialOffset=128, changes=[dict(block=4, delta=7)])
        row, = compare_copies(raw, shifts, {'single': trace}, template)
        self.assertTrue(row['observed']['comparison']['consistent'])
        self.assertEqual(row['control']['start'], 143)
        self.assertFalse(row['control']['comparison']['consistent'])
        trace['changes'].append(dict(block=8, delta=3))
        with self.assertRaises(ValueError):
            compare_copies(raw, shifts, {'single': trace}, template)

    def test_invalid_metadata_cannot_support_alignment(self):
        for lines in (['11 66', '10 800'], ['10 66', '11 799'], ['10 0', '11 866']):
            with self.assertRaises(ValueError):
                packet_index(lines, 866)
        with self.assertRaises(ValueError):
            packet_index(['10 66', '11 65'], 131)
        with self.assertRaises(ValueError):
            classify([65, 865], 820, 66)


if __name__ == '__main__':
    unittest.main()
