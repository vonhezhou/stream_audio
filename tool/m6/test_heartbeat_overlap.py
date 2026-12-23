from pathlib import Path
import unittest

from heartbeat_overlap import RUNS, analyze, heartbeats, matches


class HeartbeatTest(unittest.TestCase):
    def test_snapshot_dedup_and_inconsistent_clocks(self):
        event = dict(delayedAtUs=80000, epochUs=81000, lastDelayUs=30000)
        self.assertEqual(heartbeats([event, dict(event, epochUs=93000)]), {80000: 30000})
        for update in (dict(lastDelayUs=31000), dict(delayedAtUs=79000), dict(epochUs=70000)):
            with self.assertRaises(ValueError):
                heartbeats([event, {**event, **update}])

    def test_close_recoveries_need_common_interval(self):
        samples = [{100: 10}, {105: 50}, {110: 80}]
        self.assertFalse(list(matches(samples, 9)))
        group, = matches(samples, 10)
        self.assertEqual(group['commonIntervalUs'], [80, 100])
        self.assertFalse(list(matches([*samples[:2], {110: 100}], 10)))

    def test_archive_separates_native_empty_and_timer_recovery(self):
        root = Path(__file__).parent / 'results/2026-12-21'
        runs = [analyze(root, pattern) for pattern in RUNS]
        self.assertEqual([len(r['aligned']) for r in runs], [2, 1, 5, 1])
        group, = [g for r in runs for g in r['aligned'] if g['gaps']]
        self.assertEqual(group['recoverySpreadUs'], 163)
        self.assertEqual(group['previousSpreadUs'], 148417)
        self.assertEqual([g['lastAckUs']-group['gaps'][-1]['previousBoundaryMainUs']
                          for g in group['gaps'][:2]], [42861, 32263])
        self.assertEqual(len(group['gaps']), 3)
        first, second, early = group['gaps']
        for gap in group['gaps']:
            self.assertTrue(gap['sameHeartbeat'])
            self.assertFalse(gap['planned'])
            self.assertTrue(0 < gap['mainAfterPreviousTickUs'] < 20000)
        # 650 ms 组的上一段主线程记录之后，另外两个 Dart 进程仍有提交确认。
        for peer in (first, second):
            self.assertLess(early['previousBoundaryMainUs'], peer['lastAckUs'])
            self.assertLess(peer['lastAckUs'], early['emptyUs'])
