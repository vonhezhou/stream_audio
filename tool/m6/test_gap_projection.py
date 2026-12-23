import unittest
from pathlib import Path

from gap_projection import analyze, compare, project


def sample(wall, position, gaps, *, age=0, empty=False):
    return dict(wallUs=wall, elapsedUs=wall+4000, positionUs=position, gaps=gaps,
                backwards=False, lastEventAgeUs=age, phase='gap' if empty else 'playing',
                state='buffering' if empty else 'playing', bufferedUs=0 if empty else 500000)


class ProjectionTest(unittest.TestCase):
    def test_exclude_stale_snapshot_and_do_not_reuse_after_gap(self):
        rows = [sample(100, 10, 0, age=30), sample(200, 120, 0, age=20),
                sample(300, 170, 1, age=1, empty=True), sample(500, 180, 2, empty=True)]
        gaps, controls = project(rows)
        self.assertEqual(controls, [0])
        self.assertEqual(gaps[0]['estimatedDelayUs'], 70)
        self.assertEqual(gaps[0]['projectedUs'], 4230)
        self.assertNotIn('projectedUs', gaps[1])
        with self.assertRaises(ValueError):
            project(rows[:2]+rows[3:])

    def test_negative_estimate_and_missing_initial_anchor_remain_visible(self):
        rows = [sample(100, 50, 1, empty=True), sample(200, 60, 1),
                sample(220, 90, 2, empty=True)]
        gaps, _ = project(rows)
        self.assertNotIn('projectedUs', gaps[0])
        self.assertEqual(gaps[1]['estimatedDelayUs'], -10)
        self.assertNotIn('projectedUs', gaps[1])

    def test_pairing_uses_delivery_even_when_projection_reverses_order(self):
        def run(low, data):
            return dict(originUs=[low, low+10], gaps=[dict(reportUs=r, projectedUs=p) for r, p in data])
        pairs = compare({0: run(0, [(500, 480)]), 200: run(20, [(550, 340), (201000, 460)]),
                         650: run(10, [])})
        pair, = pairs
        self.assertEqual(pair['deliveryUs'], [60, 80])
        self.assertEqual(pair['projectedUs'], [-130, -110])

    def test_native_empty_order_can_differ_from_nearby_dart_reports(self):
        data = analyze(Path(__file__).parent/'results/2026-12-21/converter-clock')
        pairs = data['timing']['pairs']
        peer, = [p for p in pairs if p['peerMs'] == 650]
        self.assertEqual([p['recordedDeliveryDeltaUs'] for p in pairs], [0, 0])
        self.assertEqual(peer['nativeDeltaUs'], -149657)
        self.assertLess(peer['deliveryUs'][0], 0)
        self.assertGreater(peer['deliveryUs'][1], 0)
        self.assertLess(peer['projectedUs'][1], 0)
        for pair in pairs:
            low, high = pair['projectedUs']
            self.assertLessEqual(low, pair['nativeDeltaUs'])
            self.assertGreaterEqual(high, pair['nativeDeltaUs'])
        history = data['historical']
        invalid = [gap for r in history['runs'].values() for gap in r['gaps']
                   if gap.get('estimatedDelayUs', 0) < 0]
        self.assertEqual(len(invalid), 4)
        self.assertTrue(all('projectedUs' not in gap for gap in invalid))
        self.assertFalse(any('projectedUs' in p for p in history['pairs']
                             if p['reportUs'] == 91905058))
