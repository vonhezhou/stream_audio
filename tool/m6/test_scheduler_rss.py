from pathlib import Path
import unittest

from scheduler_rss import report, timeline


class SchedulerRssTest(unittest.TestCase):
    events = [dict(phase=phase, pid=1, epochUs=t, elapsedUs=t, rssBytes=rss)
              for phase, t, rss in [('playing', 10, 300), ('gap', 15, 1),
                                    ('playing', 20, 100), ('playing', 30, 200)]]

    def test_uses_periodic_samples_and_counts_starts_once(self):
        row = timeline(self.events, [20, 10], [30, 32])
        self.assertEqual(row['largestDrop']['bytes'], 200)
        self.assertEqual(row['largestDrop']['sharedStarts'], 1)
        self.assertEqual(row['largestDrop']['outsideStarts'], 0)
        self.assertEqual(row['firstShared']['after']['epochUs'], 20)
        self.assertIsNone(row['firstOutside']['after'])

    def test_missing_before_sample_and_no_drop(self):
        row = timeline(self.events[2:], [1], [])
        self.assertIsNone(row['firstShared']['before'])
        self.assertIsNone(row['largestDrop'])
        self.assertIsNone(row['firstOutside'])

    def test_rejects_reordered_or_mixed_process_samples(self):
        for change in [dict(pid=2), dict(epochUs=10)]:
            with self.assertRaises(ValueError):
                timeline(self.events[:2]+[dict(self.events[2], **change)], [], [])


    def test_parallel_archives_preserve_interruptions_and_filter_injected_stalls(self):
        root = Path(__file__).parent/'results/2026-12-22'
        mixed = report(root/'mixed-window-5760')
        self.assertEqual(mixed['sharedOutside'], 100)
        self.assertEqual([r['outside'] for r in mixed['runs'].values()], [33, 43, 36])
        for mode, row in mixed['runs'].items():
            self.assertEqual(row['terminal'], 'drained' if mode == 200 else 'interrupted')
            drop = row['largestDrop']
            self.assertLess(drop['after']['epochUs'], row['firstShared']['epochUs'])
            self.assertLess(row['firstShared']['after']['epochUs'], row['firstOutside']['epochUs'])
        control = report(root/'main-cpu/parallel')
        self.assertEqual(control['sharedOutside'], 0)
        for row in control['runs'].values():
            self.assertEqual(row['terminal'], 'drained')
            self.assertIsNone(row['firstOutside'])
