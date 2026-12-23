import unittest

import numpy as np

from test_virtio_fill import marker as ambiguous_marker
from virtio_fill import control, diagnose
from virtio_template import compare, learn, negative_windows, stereo_phase, unshifted_copy


def marker(length):
    phase = np.arange(length)[:, None] * np.pi / 4 + np.pi / 8
    return np.rint(2 * np.cos(phase + [0, np.pi / 4])).astype('<i2')


class TemplateTest(unittest.TestCase):
    def setUp(self):
        self.template = learn([marker(48)])

    def test_common_edge_transient_cancels_without_adjusting_phase(self):
        signal = marker(48)[-11:]
        edge = np.array([30000] + [0] * 9 + [-30000], dtype='<i2')
        exact = stereo_phase(signal + edge[:, None], self.template)
        self.assertEqual(exact['fixed'], 1)
        self.assertLess(exact['alternateMax'], 1)
        wrong = stereo_phase(marker(48)[-12:-1] + edge[:, None], self.template)
        self.assertLess(wrong['fixed'], wrong['alternateMax'])
        self.assertEqual(wrong['alternateMax'], 1)

    def test_stereo_phase_requires_a_period_and_nonzero_difference(self):
        self.assertIsNone(stereo_phase(marker(8)[:7], self.template)['fixed'])
        mono = np.full((10, 2), 32767, dtype='<i2')
        self.assertIsNone(stereo_phase(mono, self.template)['fixed'])
        with self.assertRaisesRegex(ValueError, 'stereo difference'):
            stereo_phase(marker(10), mono[:8])

    def test_other_copy_control_excludes_shifted_boundary(self):
        trace = dict(initialOffset=10, changes=[
            dict(block=100, delta=3), dict(block=300, delta=5)])
        self.assertEqual(unshifted_copy(trace, 200), 213)
        self.assertIsNone(unshifted_copy(trace, 300))

    def test_phase_is_relative_to_end_before_edge_exclusion(self):
        np.testing.assert_array_equal(self.template, marker(8))
        for length in (16, 20, 34, 35, 39, 66):
            data = marker(72)[-length:]
            self.assertTrue(compare(data, self.template)['consistent'])
            wrong = marker(73)[-length:]
            self.assertFalse(compare(wrong, self.template)['consistent'])
        self.assertIsNone(compare(marker(15), self.template))

    def test_stereo_and_unique_phase_required(self):
        data = marker(32)
        for other in (data[:, ::-1], data[:, [0, 0]], data * 2, np.zeros_like(data)):
            self.assertFalse(compare(other, self.template)['consistent'])
        # 整点采样的余弦量化后，相邻相位同样在容差内，不应计为唯一命中。
        ambiguous = ambiguous_marker(48)
        result = compare(ambiguous, learn([ambiguous]))
        self.assertEqual(result['maxError'], 0)
        self.assertEqual(result['alternateMin'], 1)
        self.assertFalse(result['consistent'])
        self.assertEqual(negative_windows(data, self.template)['withinTolerance'], 25)
        self.assertEqual(negative_windows(np.zeros_like(data), self.template)['withinTolerance'], 0)

    def test_only_inserted_frames_are_candidates(self):
        raw = control()
        block = 10 * 1056
        for data in (raw, np.concatenate([raw[:block], raw[block+20:]])):
            report = diagnose(data, 1056)
            self.assertNotIn('unresolved', report)
            self.assertEqual(report['candidates'], [])
            self.assertNotIn('otherShifts', report)
        self.assertEqual(report['channels'][0]['trace']['changes'][0]['delta'], -20)
        gap = marker(48)[-20:]
        data = np.concatenate([raw[:block], gap, raw[block:]])
        report = diagnose(data, 1056)
        shift, = report['otherShifts']
        self.assertIsNone(shift['signature'])
        self.assertEqual(shift['start'], block)
        self.assertTrue(compare(data[block:block+shift['frames']], self.template)['consistent'])
        self.assertFalse(report['channels'][0]['calibration']['passed'])
