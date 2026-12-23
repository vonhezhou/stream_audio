import unittest

import numpy as np

from virtio_fill import control, diagnose, signature


def marker(length):
    phase = np.arange(length)[:, None] * np.pi / 4
    return np.rint(2 * np.cos(phase + [0, np.pi / 4])).astype('<i2')


class VirtioFillTest(unittest.TestCase):
    def test_detects_fill_without_passing_control_or_fixing_audio(self):
        raw = control()
        block = 9 * 1056
        signal = np.concatenate([raw[:block], marker(66), raw[block:]])
        result = diagnose(signal, 1056)
        self.assertEqual(result['frames'], len(raw) + 66)
        self.assertEqual(len(result['candidates']), 1)
        gap = result['candidates'][0]
        self.assertEqual(gap['start'], block)
        self.assertTrue(gap['signature']['matched'])
        for row in result['channels']:
            self.assertFalse(row['calibration']['passed'])

    def test_rejects_zero_repeat_and_wrong_phase_or_gain(self):
        fill = marker(66)
        for samples in (np.zeros_like(fill), np.full_like(fill, 2),
                        fill[:, ::-1], fill[:, [0, 0]], fill * 2):
            self.assertFalse(signature(samples)['matched'])
        self.assertIsNone(signature(fill[:32]))

    def test_no_inference_across_missing_second_channel(self):
        data = control()
        data[:, 1] = 0
        report = diagnose(data, 1056)
        self.assertIn('unresolved', report)
        self.assertNotIn('candidates', report)

    def test_split_uses_its_own_origin_and_ignores_inter_playback_spacing(self):
        one = control()[4800:28800]
        block = 14 * 1056
        data = np.concatenate([one, np.zeros((7000, 2)), one[:block], marker(66), one[block:]])
        self.assertEqual(diagnose(data, 1056, 0)['candidates'], [])
        result = diagnose(data, 1056, 1)
        self.assertEqual(result['candidates'][0]['start'], 31000 + block)
        self.assertTrue(result['candidates'][0]['signature']['matched'])
        self.assertNotIn('calibration', result['channels'][0])

    def test_reverse_order_reports_fill_for_first_split_only(self):
        one = control()[4800:28800]
        block = 7 * 1056
        data = np.concatenate([one[:block], marker(66), one[block:], np.zeros((7000, 2)), one])
        split = diagnose(data, 1056, 1, split_first=True)
        self.assertEqual(split['playback'], 'split')
        self.assertEqual(split['copyIndex'], 0)
        self.assertEqual(split['candidates'][0]['start'], block)
        self.assertEqual(diagnose(data, 1056, 0, split_first=True)['candidates'], [])
        with self.assertRaisesRegex(ValueError, 'independent playbacks'):
            diagnose(data, 1056, split_first=True)

    def test_double_fill_with_phase_restart_is_not_a_single_match(self):
        raw = control()
        block = 10 * 1056
        data = np.concatenate([raw[:block], marker(66), marker(66), raw[block:]])
        report = diagnose(data, 1056)
        self.assertEqual(report['candidates'], [])
        shift, = report['otherShifts']
        self.assertFalse(shift['signature']['matched'])
        self.assertEqual([part['matched'] for part in shift['halves']], [True, True])

    def test_short_shift_cannot_pass_even_with_matching_phase(self):
        raw = control()
        block = 10 * 1056
        data = np.concatenate([raw[:block], marker(34), raw[block:]])
        shift, = diagnose(data, 1056)['otherShifts']
        self.assertIsNone(shift['signature'])
        self.assertNotIn('matched', shift['shortSpectrum'])
