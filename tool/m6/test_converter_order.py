import unittest

from converter_order import block_order, concurrent, order, summarize


class ConverterOrderTest(unittest.TestCase):
    def test_two_uncertainties_must_not_be_counted_as_overlap(self):
        self.assertEqual(order(20, 10), 'uncertain')
        self.assertEqual(order(-20, 10), 'uncertain')
        self.assertEqual(order(21, 10), 'aacFirst')
        self.assertEqual(order(-21, 10), 'noticeFirst')

    def test_count_files_not_gap_reports_and_separate_startup(self):
        events = [(0, 'mp3'), (20, 'aac'), (60, 'mp3Notice'), (80, 'aacNotice'),
                  (100, 'mp3'), (110, 'aac'), (180, 'mp3Notice'), (210, 'aacNotice'),
                  (300, 'mp3'), (305, 'aac'), (345, 'mp3Notice'), (350, 'aacNotice')]
        gaps = [dict(segment=4, codec='mp3', playedUs=i) for i in (1000, 2000)]
        gaps.append(dict(segment=8, codec='adts', playedUs=1))
        report = summarize(events, 9, gaps, 10)
        self.assertEqual(report['totals'], {key: {'aacFirst': 1}
                         for key in ('startup', 'withGap', 'withoutGap')})
        self.assertEqual(len(report['exceptions'][1]['gaps']), 2)

    def test_compare_only_positive_shared_interior_and_ignore_startup(self):
        def run(start):
            return {'exceptions': [dict(segment=i, order='aacFirst', aacStartUs=start,
                                        mp3NoticeUs=100, gaps=[]) for i in (1, 4)]}
        self.assertEqual(concurrent({0: run(10), 200: run(80)}, 10), [])
        shared, = concurrent({0: run(10), 200: run(79)}, 10)
        self.assertEqual(shared['commonUs'], 1)
        self.assertEqual(shared['segments'], [4, 4])

    def test_native_empty_at_mp3_end_keeps_signed_block_offsets(self):
        lines = ['PCM_BLOCK mp3 35806 1058 100 101 102', 'PCM_BLOCK adts 0 2048 150 151 152']
        report = dict(batches=3, blocks=2, details=[dict(positionUs=384000, epochUs=120)])
        sample, = block_order(lines, report)['mp3Gaps']
        self.assertEqual(sample, dict(segment=1, playedUs=384000,
                                     mp3ReadyAfterEmptyUs=-20, aacReadyAfterEmptyUs=30))
        with self.assertRaisesRegex(ValueError, 'Missing block'):
            block_order(lines[:1], report)
