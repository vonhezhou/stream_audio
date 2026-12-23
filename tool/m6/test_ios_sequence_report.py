import unittest

from sequence_soak_report import summarize_native


class AppleNativeReportTest(unittest.TestCase):
    def setUp(self):
        self.events = ['pid 42', 'completed 9600 3686400000 gaps 0']
        self.samples = [dict(elapsedSec=t, rssBytes=2**25, footprintBytes=2**23)
                        for t in range(0, 3687, 15)]

    def test_incomplete_capture(self):
        for rows in (self.samples[:-6], self.samples[:42] + self.samples[45:]):
            with self.assertRaises(ValueError):
                summarize_native(self.events, rows)
        with self.assertRaises(ValueError):
            summarize_native(self.events[:1], self.samples)

    def test_gap_retains_memory_trend(self):
        self.events[1] = 'completed 9600 3686400000 gaps 1'
        report = summarize_native(self.events, self.samples)
        self.assertFalse(report['playbackPassed'])
        self.assertEqual(report['footprintMiB']['fiveMinuteMediansFromMinute5'], [8.0] * 11)
        self.assertEqual(report['rssMiB']['linearSlopePerHour'], 0)


if __name__ == '__main__':
    unittest.main()
