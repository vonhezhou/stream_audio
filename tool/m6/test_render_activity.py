import json
from pathlib import Path
import unittest

from render_activity import bracket, origin6, replay, ticks


class RenderActivityTest(unittest.TestCase):
    def test_fractional_origin_at_wall_clock_scale(self):
        epoch = 1797873344159069
        base = 3*epoch
        # 相位差 1/6 微秒会改变刚好落在边界上的周期归属。
        origin = origin6([(1, base+1), (2, base)])
        self.assertEqual(origin, 6*epoch+1)
        self.assertEqual(ticks(epoch, epoch+32000, origin), [0, 1, 2])
        self.assertEqual(ticks(epoch, epoch+32000, 6*epoch), [0, 1, 2, 3])

    def test_sampling_hole_cannot_extend_user_plateau(self):
        rows = [(7, t, t+1, user, 0) for t, user in
                [(0, 4), (6000, 7), (8000, 7), (10000, 9)]]
        with self.assertRaisesRegex(ValueError, 'sampling hole'):
            bracket(rows, 6001, 8000)
        rows[0] = (7, 4000, 4001, 7, 0)
        with self.assertRaisesRegex(ValueError, 'counter advances'):
            bracket(rows, 6001, 8000)
        rows[0] = (7, 4000, 4001, 4, 0)
        self.assertEqual(bracket(rows, 6001, 8000), (4000, 10001))

    def test_replay_preserves_disagreement_with_source_tags(self):
        root = Path(__file__).parent/'results/2026-12-22'
        report = replay(root)
        self.assertEqual(report, json.loads((root/'render-activity.json').read_text()))
        self.assertEqual(len(report), 50)
        self.assertEqual([k for k, r in report.items() if 'invalid' in r],
                         ['process-activity/late-start/process-pause/pause-0'])
        by_pid = {r['pid']: r for r in report.values() if 'pid' in r}
        self.assertEqual(len(by_pid), 49)
        self.assertEqual(by_pid[53772]['missing'], [])
        self.assertEqual(by_pid[53772]['windows'][0]['inside'], [548])
        self.assertEqual(by_pid[26146]['windows'][0]['outer'], [560, 561])
        self.assertEqual(by_pid[26146]['afterLast'], [
            dict(tick=562, medianDelayUs=631.8, earliestDelayUs=402.0)])
        for key, expected in [('inside', (39, 2, 5)), ('outer', (43, 6, 1))]:
            hits = extra = missed = 0
            for row in by_pid.values():
                actual = set(row['missing'])
                observed = {t for w in row['windows'] for t in w[key]}
                hits += len(actual & observed)
                extra += len(observed - actual)
                missed += len(actual - observed)
            self.assertEqual((hits, extra, missed), expected)
