import unittest

import numpy as np

from android_wave import calibrate, measure, reference, third_pcm


class WaveTest(unittest.TestCase):
    def compare(self, second):
        # 长静音不能因 FFT 舍入误差而被识别为最高相关区间。
        source = reference()
        signal = np.r_[np.zeros(8000), source, np.zeros(7000), second, np.zeros(80000)]
        return measure(signal)

    def test_control_rejects_spacing_change_even_when_both_signals_are_intact(self):
        source = reference()
        for gap in (4800, 4834):
            signal = np.r_[np.zeros(4800), source, np.zeros(gap), source, np.zeros(4800)]
            result = calibrate(signal)
            self.assertEqual(result["spacing"], 24000 + gap)
            self.assertEqual(result["passed"], gap == 4800)

    def test_short_middle_needs_both_joins_even_if_outer_positions_match(self):
        source = reference()
        def capture(second):
            return third_pcm(np.r_[np.zeros(8000), source, np.zeros(7000), second, np.zeros(8000)])

        self.assertTrue(capture(source * .25)['passed'])
        for split in (11999, 12575):
            second = np.r_[source[:split], 0, source[split:]]
            self.assertFalse(capture(second)['passed'])
        result = capture(np.r_[source[:11999], 0, source[11999:12574], source[12575:]])
        self.assertEqual(result['whole'][1][0], 39000)
        self.assertEqual(result['middle'][1][0], 39001)
        self.assertFalse(result['passed'])

    def test_whole_playbacks_touching_recording_endpoints(self):
        source = reference()
        result = third_pcm(np.r_[source, np.zeros(7000), source])
        self.assertEqual(result['whole'], [(0, 1.0), (31000, 1.0)])
        self.assertTrue(result['passed'])

    def test_exact_comparison_rejects_one_changed_sample_and_unstable_control(self):
        source = reference()
        control = np.r_[source, np.zeros(4800), source]
        signal = control.copy()
        signal[28800 + 12575] += 1
        result = third_pcm(signal, control)
        self.assertEqual(result['differences'], [0, 1])
        self.assertFalse(result['passed'])
        with self.assertRaises(ValueError):
            third_pcm(control, signal)

    def test_cancelled_signal_outside_matching_content_is_rejected(self):
        source = reference()
        control = np.r_[source, np.zeros(4800), source]
        signal = np.r_[control, np.zeros(1024)]
        signal[24500:25076] = 1799
        result = third_pcm(signal, control)
        self.assertEqual(result['differences'], [0, 0])
        self.assertEqual(result['outside'], 576)
        self.assertFalse(result['passed'])

    def test_exact_join_silence_requires_intact_audio_and_remains_a_failure(self):
        source = reference()
        control = np.r_[source, np.zeros(4800), source]
        split = 12575
        signal = np.r_[source, np.zeros(4800), source[:split], np.zeros(737), source[split:]]
        result = third_pcm(signal, control)
        self.assertFalse(result['passed'])
        self.assertEqual(result['exactJoinSilence'], [dict(playback=2, frame=split, silence=737)])
        for offset in (28800+split+1, len(signal)-10):
            changed = signal.copy()
            changed[offset] += 1
            self.assertEqual(third_pcm(changed, control)['exactJoinSilence'], [])

    def test_gain_only(self):
        for window in self.compare(reference() * 0.25).values():
            self.assertEqual(window["shift"], [0, 0])
            self.assertEqual(window["before"], [(8000, 1.0), (39000, 1.0)])

    def test_one_frame_at_boundary(self):
        source = reference()
        for delta in (-1, 1):
            with self.subTest(delta=delta):
                second = np.r_[source[:11999], source[11999-delta:]]
                for window in self.compare(second).values():
                    self.assertEqual(window["shift"], [0, delta])


if __name__ == "__main__":
    unittest.main()
