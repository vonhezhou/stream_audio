import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from pulse_gap_stages import analyze, classify, final_poll
from pulse_production import queue_diagnostic, tail_gap, slot_timing


class GapStageTest(unittest.TestCase):
    def test_first_slot_requires_ceil_and_same_output(self):
        def poll(t, frames):
            return 'C 0 %d 600 %d ' % (t, frames) + '0 '*12 + str(1000+t)+'\n'
        result = dict(opens=2, frames=[240], needWallUs=1000,
                      fromNeedUs=dict(credit=85, slot=92))
        start = 'G\n'+poll(40, 220)
        second = 'G\n'+poll(10, 600)
        with self.assertRaisesRegex(ValueError, 'Missing first completion'):
            slot_timing(start+second, result.copy())
        trace = start+poll(80, 221)+second
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        server = Path(directory.name)/'server'
        server.write_text('D 1081 884 0')
        with self.assertRaisesRegex(ValueError, 'Server read'):
            slot_timing(trace, result.copy(), server)
        server.write_text('D 1040 880 0\nD 1060 884 0')
        slot_timing(trace, result, server)
        self.assertEqual(result['slotTrace']['confirmAfterReadUs'], 20)
        trace = result['slotTrace']
        self.assertEqual((trace['confirmedUs'], trace['eventAfterConfirmUs'],
                          trace['requestAfterEventUs']), (80, 5, 7))

    def test_shifted_tail_and_intrinsic_silence(self):
        a, b, zero = b'a'*4, b'b'*4, bytes(4)
        reference = a + zero + b + a
        gaps, _ = queue_diagnostic(a + zero*4 + b + zero*2 + a, 0, reference)
        self.assertEqual(gaps, [[2, 3], [6, 2]])
        self.assertEqual(tail_gap(gaps, 3), 2)
        self.assertEqual(tail_gap(gaps, 1), 0)
        self.assertIsNone(tail_gap(None, 3))

    def test_tail_attribution_and_clock_uncertainty(self):
        row = dict(target=116, tailFrames=16, clockSpreadUs=2, writeAfterEndUs=20,
                   endAfterReadyUs=20, server=dict(emptyFrames=[100]))
        server = dict(end=116, releaseUs=120, receivedUs=140, queuedUs=160)
        window = dict(frame=100, silence=3, server=server, boundary=True,
                      events=[['W', 100, 125, 116]], bounds=dict(startUs=100))
        for empty, stage in [(55, 'beforeReady'), (65, 'readyToEof'), (90, 'eofToWrite'),
                             (102, 'uncertain'), (110, 'writeToRelease'),
                             (130, 'releaseToReceive'), (150, 'receiveToQueue')]:
            server['underrunUs'] = empty
            self.assertEqual(classify(row, window)['stage'], stage)
        with self.assertRaisesRegex(ValueError, 'coordinates'):
            analyze(dict(row, windows=[window], gaps=[[105, 3]]))
        server['underrunUs'] = None
        with self.assertRaisesRegex(ValueError, 'matching underrun'):
            classify(row, window)

    def test_separate_poll_from_time_before_tail_write(self):
        row = dict(target=500, writeAfterEndUs=80, clockSpreadUs=3,
                   window=[['C', 30, 40], ['W', 100, 130, 500]])
        self.assertEqual(final_poll(row), dict(eofToPollUs=10, pollUs=10, pollToWriteUs=60))
        self.assertIsNone(final_poll(dict(row, clockSpreadUs=10)))
        row['window'].insert(1, ['C', 50, 55])
        self.assertIsNone(final_poll(row))

    def test_flush_matches_one_tail_and_one_clock_interval(self):
        from pulse_production import flush_timing
        events = [['C', 0, 10, 128], ['W', 100, 110, 144], ['C', 130, 132, 144]]
        sample = [16, 11, 0, 50, 12, 60, 20, 98, 39]
        report = flush_timing(events, [sample])
        self.assertEqual(report['convert'], dict(wallUs=10, cpuUs=8))
        self.assertEqual(report['beforeConvert'], dict(wallUs=39, cpuUs=12))
        self.assertEqual(report['afterConvert'], dict(wallUs=38, cpuUs=19))
        for invalid in [[], [sample, sample], [[15, *sample[1:]]],
                        [sample[:-1]+[10]], [sample[:-2]+[101, 39]]]:
            with self.assertRaises(ValueError):
                flush_timing(events, invalid)
