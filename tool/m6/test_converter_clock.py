import unittest

from converter_clock import bounds, gap_phases, check_delivery


class ClockTest(unittest.TestCase):
    def setUp(self):
        self.events = [(100, 'mp3'), (200, 'aac'), (400, 'mp3Notice'), (500, 'aacNotice'),
                       (900, 'mp3'), (1000, 'aac'), (1200, 'mp3Notice'), (1300, 'aacNotice')]
        self.records = [
            dict(phase='start', pid=1, mode='decoded', batches=6),
            dict(phase='playing', pid=1, elapsedUs=450, marks=3, decoders=3),
            dict(phase='drained', pid=1, elapsedUs=1600, marks=6, decoders=6,
                 completed=6, gaps=0, stalls=0, opens=1),
        ]

    def test_ogg_mark_uses_prior_aac_and_next_mp3_without_wall_clock(self):
        self.assertEqual(bounds(self.records, self.events, 10), (40, 460))

    def test_incomplete_log_cannot_shift_all_following_indices(self):
        with self.assertRaisesRegex(ValueError, 'Missing or extra'):
            bounds(self.records, self.events[1:], 10)
        self.records[-1]['gaps'] = 1
        with self.assertRaisesRegex(ValueError, 'gap events'):
            bounds(self.records, self.events, 10)

    def test_rejects_impossible_clock_instead_of_picking_nearest_event(self):
        self.records[-1]['elapsedUs'] = 700
        with self.assertRaisesRegex(ValueError, 'consistent clock'):
            bounds(self.records, self.events, 10)

    def test_missing_injection_cannot_inflate_distance_to_nearest_stall(self):
        self.records[-1]['stalls'] = 1
        with self.assertRaisesRegex(ValueError, 'stall events'):
            bounds(self.records, self.events, 10)

    def test_rejects_counter_regression_even_when_clock_bounds_agree(self):
        self.records.insert(2, dict(phase='playing', pid=1, elapsedUs=500, marks=2, decoders=3))
        with self.assertRaisesRegex(ValueError, 'Non-monotonic marks'):
            bounds(self.records, self.events, 10)

    def add_gap(self, position):
        self.records[0].update(segmentUs=384000, requests=6)
        self.records[-1]['gaps'] = 1
        self.records.insert(1, dict(phase='gap', pid=1, gaps=1, elapsedUs=300,
            positionUs=position * 3840, state='buffering', bufferedUs=0, marks=0,
            decoders=3, epochUs=450))

    def test_boundary_keeps_previous_codec_and_preserves_uncertainty(self):
        self.add_gap(100)
        gap, = gap_phases(self.records, self.events, 10)
        self.assertTrue(gap['atBoundary'])
        self.assertEqual((gap['codec'], gap['playedUs']), ('mp3', 384000))
        lo, hi = gap['noticeRelativeUs']
        self.assertLess(lo, 0)
        self.assertGreater(hi, 0)

    def test_ogg_has_no_borrowed_converter_event(self):
        self.add_gap(201)
        gap, = gap_phases(self.records, self.events, 10)
        self.assertEqual(gap['codec'], 'oggOpus')
        self.assertNotIn('noticeRelativeUs', gap)
        self.assertNotIn('startRelativeUs', gap)
        self.assertGreater(gap['nextStartRelativeUs'][0], 0)

    def test_notice_after_empty_can_precede_delivery(self):
        self.add_gap(50)
        native = [dict(positionUs=192000, epochUs=350)]
        phases = gap_phases(self.records, self.events, 10, native)
        self.assertEqual(check_delivery(phases)['notice']['betweenEmptyAndDelivery'],
                         [dict(segment=1, afterEmptyUs=50, beforeDeliveryUs=50)])
        native[0]['positionUs'] += 1
        with self.assertRaisesRegex(ValueError, 'Mismatched native gap'):
            gap_phases(self.records, self.events, 10, native)

    def test_cannot_classify_a_gap_before_decoder_request(self):
        self.add_gap(201)
        self.records[1]['decoders'] = 2
        with self.assertRaisesRegex(ValueError, 'ahead of decoder'):
            gap_phases(self.records, self.events, 10)
