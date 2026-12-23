import unittest
from unittest.mock import patch

import numpy as np

from linux_wave import compare_whole, host_command
from pulse_memory_report import linux_rss
from pulse_client_play import check_pressure, locate_gaps, service_bounds, gap_evidence, stage_report, write_intervals


class WholeWaveTest(unittest.TestCase):
    def test_thread_samples_must_fit_inside_dispatch_window(self):
        from pulse_production import dispatch_trace, dispatch_window
        lines = ['E 149 4 4', 'R 150 4 5', 'S 100 1 105', 'S 109 3 110', 'S 118 1 120', 'S 125 3 141']
        trace = dispatch_trace(lines, 100)
        self.assertEqual(dispatch_window(trace, 4, 40)['thread'],
            dict(samples=2, waiting=1, running=1, maxQueryUs=2, maxIntervalUs=22))
        self.assertEqual(dispatch_window(trace, 30, 38)['thread']['samples'], 0)
        for row in ['S 140 1 142', 'S 143 3 142', 'S 145 6 146']:
            with self.assertRaises(ValueError):
                dispatch_trace(lines+[row], 100)

    def test_dispatch_clips_control_time_and_excludes_unsampled_edges(self):
        from pulse_production import dispatch_trace, dispatch_window
        lines = ['C 100 0 5', 'L 104 0 6', 'T 107 0 7', 'F 108 0 8',
                 'M 110 8 9', 'C 132 0 10', 'F 138 0 12', 'R 140 8 13', 'C 145 0 14']
        trace = dispatch_trace(lines, 100)
        self.assertEqual(dispatch_window(trace, 3, 35), dict(controlUs=8, controlCount=2,
            observations=5, cover=dict(startUs=0, endUs=38, cpuUs=7, before='C', after='F'),
            sampledUs=28, cpuUs=4, longest=dict(startUs=10, endUs=32,
            before='M', after='C', wallUs=22, cpuUs=1)))
        self.assertEqual(dispatch_window(trace, 12, 30), dict(controlUs=0, controlCount=0,
            observations=0, cover=dict(startUs=10, endUs=32, cpuUs=1, before='M', after='C')))
        for bad in [lines[1:], lines[:3]+lines[4:], lines[:5]+['M 112 8 2']+lines[5:],
                    lines[:6]+lines[7:], lines[:7]]:
            with self.assertRaises(ValueError):
                dispatch_trace(bad, 100)

    def test_independent_sampler_uses_complete_packet_and_query_end(self):
        from pulse_production import sampled_readiness
        samples = ['Z 101 27 102', 'Z 103 28 104', 'Z 105 22 106',
                   'Z 109 60 112', 'Z 114 98 116']
        packets = ['P 108 28', 'P 111 60', 'P 116 98']
        blocks = [dict(headerUs=t) for t in (8,11,16)]
        sampled_readiness(samples, packets, blocks, 100)
        self.assertEqual(blocks, [dict(headerUs=8, sampledReadyUs=4),
                                  dict(headerUs=11), dict(headerUs=16)])
        for bad in ['Z 115 100 119', 'Z 119 100 118', 'Z 120 -1 121']:
            with self.assertRaises(ValueError):
                sampled_readiness(samples+[bad], packets, blocks, 100)
        with self.assertRaises(ValueError):
            sampled_readiness(samples, packets[:-1], blocks, 100)

    def test_socket_arrival_is_compared_to_the_matching_underrun(self):
        from pulse_production import server_timing
        main = ['P 1 24', 'H 1 4', 'A 2 4', 'B 3 4', 'E 4 4', 'R 5 4',
                'P 20 48', 'H 20 4', 'A 21 4', 'B 22 4', 'E 23 4', 'R 24 4']
        output = ['Q 6 4', 'D 14 4', 'U 15 4', 'Q 25 8', 'D 26 8']
        rows = [row+' 0' for row in main+output]+['S 9 1 10', 'Z 11 48 12']
        writes = [['W', 0, 1, 1]+[0]*15+[1], ['W', 7, 8, 2]+[0]*15+[8]]
        gap = dict(frame=1)
        server_timing(rows, writes, [gap], 0, 0)
        self.assertEqual(gap['server']['socket']['sampledReadyUs'], 8)
        self.assertEqual(gap['server']['sampleBeforeEmptyUs'], 3)
        with self.assertRaises(ValueError):
            server_timing(rows+['Z 19 48 20'], writes, [], 0, 0)

    def test_readiness_needs_the_full_frame_before_the_header(self):
        from pulse_production import readable_times
        blocks = [dict(bytes=8, headerUs=10), dict(bytes=4, headerUs=25)]
        rows = ['I 100 0', 'V 101 27', 'P 110 28', 'I 111 28', 'V 112 52',
                'I 116 28', 'V 118 60', 'P 125 52']
        readable_times(rows, blocks, 100)
        self.assertNotIn('readyBeforeHeaderUs', blocks[0])
        self.assertEqual(blocks[1]['readyBeforeHeaderUs'], 13)
        self.assertEqual(blocks[0]['missingBytes'], 1)
        self.assertEqual(blocks[1]['incompleteUs'], 0)
        for bad in [rows[:-1], rows+['I 125 28', 'V 126 50'], rows[:-1]+['P 125 32'],
                    rows[1:], rows+['I 126 52'], rows+['I 126 60','V 125 64']]:
            with self.assertRaises(ValueError):
                readable_times(bad, blocks, 100)

    def test_socket_probe_validates_payload_events_without_counting_future_packets(self):
        from pulse_production import socket_times
        rows = ['H 100 8', 'A 101 33', 'X 102 0', 'B 120 8', 'E 121 8', 'R 122 8']
        result = socket_times(rows + ['H 123 4', 'A 124 0', 'B 126 4', 'E 127 4', 'R 128 4'], 100)
        self.assertEqual(result[0], dict(headerUs=0, availableUs=1, availableBytes=33, bytes=8,
            readStartUs=20, readEndUs=21, waitUs=19, readUs=1, injected=True))
        self.assertFalse(result[1]['injected'])
        for bad in [rows[:-1], rows[1:], rows[:3]+rows[4:], rows[:-1]+['R 122 4'],
                    rows[:3]+['B 101 8']+rows[4:]]:
            with self.assertRaises(ValueError):
                socket_times(bad, 100)

    def test_server_reserve_excludes_refill_and_counts_inflight_audio(self):
        from pulse_production import queue_reserve
        queued = [(450, 5), (550, 10), (620, 18)]
        consumed = [(200, 7), (400, 10), (550, 16), (600, 18)]
        sample = queue_reserve(queued, consumed, {550:17, 600:18}, 10, 18)
        self.assertEqual(sample, dict(startUs=10, endUs=18, queuedBefore=450, consumedBefore=200,
            initialFrames=250, addedFrames=100, consumedFrames=350, remainingFrames=0,
            underruns=[550]))
        self.assertEqual(queue_reserve(queued, consumed, {}, 5, 10)['initialFrames'], 0)
        with self.assertRaises(ValueError):
            queue_reserve(queued, consumed, {}, 10, 10)
        with self.assertRaises(ValueError):
            queue_reserve(queued, [(451,7)], {}, 9, 18)

    def test_server_drain_return_precedes_actual_audio_refill(self):
        from pulse_production import server_timing
        main = ['H 1 8', 'A 2 8', 'B 3 8', 'E 4 8', 'R 5 8',
                'C 7 0', 'K 8 0', 'Y 9 0', 'F 16 0',
                'H 17 4', 'A 18 4', 'B 19 4', 'E 20 4', 'R 21 4']
        sink = ['Q 6 8', 'D 10 4', 'D 17 8', 'U 18 8', 'Q 22 12', 'D 24 12']
        events = [['W', 0, 1, 2]+[0]*15+[1], ['W', 10, 11, 3]+[0]*15+[11]]
        sample = server_timing([row+' 0' for row in main+sink], events, [], 0, 0)
        self.assertEqual(sample['drainReserve']['remainingFrames'], 1)
        self.assertEqual(sample['drainReserve']['underruns'], [])
        self.assertEqual(sample['untilRefill']['remainingFrames'], 0)
        self.assertEqual(sample['untilRefill']['underruns'], [2])

    def test_service_trace_matches_split_writes_and_partial_consumption(self):
        from pulse_production import server_timing
        rows = ['R 105 4', 'R 106 8', 'R 122 4', 'Q 107 4', 'Q 109 12',
                'D 111 8', 'D 112 12', 'U 113 12', 'Q 125 16', 'D 130 16']
        events = [['W', 1, 4, 3]+[0]*15+[3], ['W', 14, 15, 4]+[0]*15+[15]]
        window = dict(frame=3)
        active = rows[:2]+['L 110 0', 'T 117 0', 'M 118 8', 'L 119 0', 'T 121 0']+rows[2:]
        result = server_timing(active, events, [window], 100, 0)
        self.assertEqual(result['emptyFrames'], [3])
        self.assertEqual(result['slowReceive']['releaseToReceiveUs'], 7)
        self.assertEqual(window['server'], dict(end=4, releaseUs=15, receivedUs=22,
            queuedUs=25, consumedUs=30, releaseToReceiveUs=7, receiveToQueueUs=3, underrunUs=13,
            monitorCallbacks=1, queryOverlapUs=4, overlappingQueries=2))
        for bad in [['L 101 0']+rows, rows[:-1], rows[:3]+rows[4:], rows[:2]+['R 104 4']+rows[3:],
                    rows[:4]+['Q 108 10']+rows[5:]]:
            with self.assertRaises(ValueError):
                server_timing(bad, events, [], 100, 0)

    def test_queue_diagnostic_preserves_natural_silence_and_missing_samples(self):
        from pulse_production import extra_silence
        a, b, c, zero = b'aaaa', b'bbbb', b'cccc', bytes(4)
        ref = a + zero + b + c
        self.assertEqual(extra_silence(ref, ref), [])
        self.assertEqual(extra_silence(a + zero*3 + b + zero + c, ref), [[2, 2], [5, 1]])
        for damaged in (a+b+c, a+zero+c, a+zero+b, a+zero+c+b):
            self.assertIsNone(extra_silence(damaged, ref))
        with self.assertRaises(ValueError):
            extra_silence(ref[:-1], ref)

    def test_codec_tail_padding_does_not_extend_monitor_guard(self):
        from pulse_production import queue_diagnostic
        zero = bytes(4)
        expected = b'aaaa' + zero + b'bbbb' + zero * 3
        for count in (0, 2):
            capture = zero + b'aaaa' + zero * (1 + count) + b'bbbb' + zero * 8
            self.assertEqual(queue_diagnostic(capture, 4, expected),
                             ([[2, count]] if count else [], 5))
        self.assertEqual(queue_diagnostic(expected, -4, expected), (None, 0))
        self.assertEqual(queue_diagnostic(expected[:-4], 0, expected), (None, -1))

    def test_codec_trace_rejects_clock_drift_and_missing_decoder_output(self):
        from pulse_production import codec_timing
        def run(skew, count):
            events = [
                ['W', 0, 5, 10, 0, 0, -1, 0, 1, 1, 0, 1, 9, 8, 0, 0, 1, 1005],
                ['W', 25, 30, 20, 0, 10, -1, 0, 0, 1, 2, 1, 40, 35, 10, 2, 0, 1030+skew],
                ['C', 48, 50, 20, 20, 20, -1, 0, 1, 1, 10, 1, -1, -1, 0, 0, 0, 1050],
            ]
            result = dict(blocks=[[1, count, 999, 1040]], frames=[22], gaps=[[10, 2]])
            codec_timing(events, result)
            return result['windows'][0]
        window = run(0, 22)
        self.assertEqual(window['blocks'], [[1, 22, -1, 40]])
        self.assertTrue(window['evidence']['exactAtReply'])
        self.assertEqual(window['intervals']['betweenUs'], 20)
        with self.assertRaises(ValueError):
            run(1001, 22)
        with self.assertRaises(ValueError):
            run(0, 21)

    def test_source_credit_respects_clock_uncertainty_and_decode_capacity(self):
        from pulse_production import source_budget
        def row(time, submitted, returned):
            return ['C', time, time, 0, returned] + [0]*13 + [submitted]
        blocks = [[1, 160, 0, 5], [2, 160, 30, 40]]
        rows = [row(6, 140, 0), row(8, 140, 0), row(35, 300, 147), row(50, 320, 294)]
        samples = source_budget(rows, blocks, 160, 1)
        self.assertEqual([r[4] for r in samples], [0, 20, 0, 0])
        self.assertEqual(samples[2][2:4], [160, 140])
        with self.assertRaisesRegex(ValueError, 'capacity'):
            source_budget(rows, blocks, 159, 1)
        with self.assertRaisesRegex(ValueError, 'final credit'):
            source_budget(rows[:-1], blocks, 160, 1)
        with self.assertRaisesRegex(ValueError, 'cursor'):
            source_budget([*rows[:3], row(39, 280, 147), rows[-1]], blocks, 160, 1)

    def test_end_timing_distinguishes_pending_decoder_and_physical_eof(self):
        from pulse_production import ending_times
        blocks = [[1, 12, 0, 10], [2, 34, 4, 40]]
        self.assertEqual(ending_times(blocks, [11, 43], [12, 48], [50], 56, 1),
                         dict(markAfterAckUs=[2, 8], beforeMarkUs=[1, 3],
                              markCallUs=[1, 5], endAfterMarkUs=2, writeAfterEndUs=6))
        for ends in ([], [50, 51], [45], [60]):
            with self.assertRaises(ValueError):
                ending_times(blocks, [11, 43], [12, 48], ends, 56, 1)
        for starts in ([11], [9, 43], [11, 49], [11, 43, 47]):
            with self.assertRaises(ValueError):
                ending_times(blocks, starts, [12, 48], [50], 56, 1)

    def test_successor_write_uses_source_boundary_even_when_tail_is_coalesced(self):
        from pulse_production import handoffs
        def write(t, target, source):
            return ['W', t, t+1, target] + [0]*14 + [source]
        events = [write(5, 76, 100), write(10, 130, 160), write(20, 220, 256)]
        events[0][12:17] = [11, 8, 37, 0, 1]
        events[1][12:17] = [23, 21, 100, 0, 1]
        blocks = [[1,100,0,4], [2,90,3,12], [3,66,17,22]]
        self.assertEqual(handoffs(events, [100, 90, 66], [7, 14, 24], 1, blocks), [
            dict(sourceFrame=100, previousTarget=76, afterMarkUs=3, betweenUs=4,
                 firstBlockBeforeMarkUs=4, afterReadyUs=3,
                 service=dict(remainingFrames=39, untilWriteUs=2)),
            dict(sourceFrame=190, previousTarget=130, afterMarkUs=6, betweenUs=9,
                 firstBlockBeforeMarkUs=-3, afterReadyUs=3, service=None)])
        for invalid in [blocks[:2], blocks[:2]+[[3,66,22,23]]]:
            with self.assertRaises(ValueError):
                handoffs(events, [100, 90, 66], [7, 14, 24], 1, invalid)
        for rows, mark in [(events[:-1], 14), (events, 22)]:
            with self.assertRaises(ValueError):
                handoffs(rows, [190, 66], [mark, 24], 1, blocks[:2])

    def test_first_submit_separates_queue_wait_from_device_credit(self):
        from pulse_production import handoffs
        events = [['W', 2, 3, 140] + [0]*14 + [160],
                  ['C', 4, 5, 140, 49], ['C', 9, 11, 140, 60],
                  ['C', 14, 16, 140, 92],
                  ['W', 18, 19, 192] + [0]*14 + [220]]
        def split(submits):
            return handoffs(events, [160,60], [7,25], 1,
                            [[1,160,0,6],[2,60,4,21]], submits, 160)[0]
        report = split([1,10])
        self.assertEqual((report['readyToSubmitUs'], report['submitToWriteUs']), (3,8))
        self.assertEqual(report['freeAtSubmitMin'], 53)
        self.assertEqual((report['collectsAfterSubmit'], report['firstCollectUs'],
                          report['lastCollectToWriteUs']), (1,4,2))
        for bad in [[1], [1,6], [1,20], [1,22]]:
            with self.assertRaises(ValueError):
                split(bad)

    def test_drain_uses_first_final_need_and_rejects_stale_or_late_events(self):
        from pulse_production import drain_timing
        stale = (400, 8, 1000)
        self.assertEqual(drain_timing([stale, (560, 13, 900), (560, 16, 300)],
                                      [100, 40], 10, 12, 20),
                         dict(needAfterMarkUs=1, endAfterReadyUs=7,
                              bufferedAtNeedUs=900, finalNeeds=2))
        early = drain_timing([(560, 11, 900)], [100, 40], 10, 12, 20)
        self.assertEqual((early['needAfterMarkUs'], early['endAfterReadyUs']), (-1, 8))
        for event in (stale, (140, 14, 900), (560, 9, 900), (560, 21, 900)):
            with self.assertRaises(ValueError):
                drain_timing([event], [100, 40], 10, 12, 20)

    def test_refresh_sampling_excludes_stale_clocks_and_separates_idle_wait(self):
        from pulse_client_play import refresh_report
        def row(t, sample):
            return ['C', t, t+10, 100] + [0]*8 + [t+5000, sample, 80, 80, 1]
        events = [row(100, 2200), row(2100, 2160), row(2200, 2199), row(2400, 2450)]
        gap = dict(bounds=dict(startUs=2100))
        report = refresh_report(events, [gap])
        self.assertEqual(report['idle'], dict(count=1, beforeNext=0, medianUs=2090, maxUs=2090))
        self.assertEqual(report['busy']['beforeNext'], 1)
        self.assertEqual([r[0] for r in gap['refresh']], [100, 2100, 2400])
        with self.assertRaises(ValueError):
            refresh_report([row(100, 99)], [])
        with self.assertRaises(ValueError):
            refresh_report([['W', *events[0][1:]]], [])

    def test_release_tracks_the_first_write_beyond_a_gap_and_rejects_discard(self):
        from pulse_client_play import release_report
        def write(start, frame, release):
            return ['W', start, start+5, frame] + [0]*8 + [start+60, start+40, 0, 0, 1, release]
        window = dict(frame=20)
        rows = [write(0, 20, 4), write(10, 30, 33), write(40, 60, 44)]
        rows[0][13] = 2  # 采样早于释放
        rows[1][12:14] = [44, 41]
        report = release_report(rows, [window], 17)
        self.assertEqual(report, dict(count=3, afterReturn=1, medianUs=4, maxUs=23,
            longestToSample=dict(count=1, targetEnd=30, releaseUs=33, sampleUs=41, delayUs=8)))
        self.assertEqual(window['dispatch'], dict(startUs=10, returnUs=15, releaseUs=33,
                                                  sampleUs=41, replyUs=44))
        for t in (-1, 9, 17):
            with self.assertRaises(ValueError):
                release_report([write(10, 20, t)], [], 17)
        with self.assertRaises(ValueError):
            release_report(rows, [], 17)
        truncated = [write(0, 20, 2), rows[1]]
        with self.assertRaises(ValueError):
            release_report(truncated, [], 17)
        self.assertEqual(len(truncated[0]), 18)

    def test_sequence_failure_keeps_server_exit_and_bounded_private_logs(self):
        from pathlib import Path
        import tempfile
        from unittest.mock import Mock
        from pulse_client_sequence import failure_record
        server = Mock()
        server.poll.return_value = -6
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/'server.log').write_bytes(b'x'*2000 + b'failed')
            (root/'source.raw').write_bytes(b'ignored')
            record = failure_record(root, (1000, [48000], 'twice', 260), server,
                                    RuntimeError('lost output'))
        self.assertEqual(record['serverExit'], -6)
        self.assertEqual(record['logs'], {'server.log': 'x'*1594+'failed'})
        self.assertEqual(record['error'], 'lost output')

    def test_muted_onset_cannot_pass_on_an_intact_middle(self):
        source = np.arange(1, 24001, dtype=float)
        signal = source.copy()
        signal[:160] = 0
        result = compare_whole(signal, 0, source, 0)
        self.assertFalse(result['passed'])
        self.assertEqual((result['first'], result['last'], result['different']), (0, 159, 160))

    def test_rejects_missing_tail_and_checks_signed_extremes_without_overflow(self):
        signal = np.array([32767, -32768], dtype='<i2')
        self.assertFalse(compare_whole(signal, 1, signal, 0)['complete'])
        self.assertFalse(compare_whole(signal, -1, signal, 0)['complete'])
        self.assertEqual(compare_whole(signal, 0, signal[::-1], 1)['maxError'], 65535)
        self.assertTrue(compare_whole(signal, 0, signal.astype(float) + 1, 1)['passed'])


class LinuxRunnerTest(unittest.TestCase):
    def test_rejects_stale_kernel_for_shorter_run_or_wrong_format(self):
        log = ('{"completed":30,"pcm":true,"pid":7,"outputs":1,"decoders":0,"marks":30,'
               '"rssBytes":1048576,"elapsedMs":12000}\nAll tests passed!')
        self.assertEqual(linux_rss(log, True, 30)['peakSampleMiB'], 1)
        for count, pcm in ((60, True), (30, False)):
            with self.assertRaises(ValueError):
                linux_rss(log, pcm, count)

    @patch('sys.platform', 'linux')
    def test_private_sink_uses_linux_plugin_without_darwin_overrides(self):
        for mode in ('FREEZE', 'SUITE', 'SOAK'):
            flag = f'--dart-define=PULSE_{mode}=true'
            command = host_command(flag)
            self.assertEqual(command[command.index('-d')+1], 'linux')
            self.assertTrue(command[-1].startswith('integration_test/'))
            self.assertIn(flag, command)
            self.assertNotIn('STREAM_AUDIO_DESKTOP_TEST_LIBRARY', ' '.join(map(str, command)))


class PauseWaveTest(unittest.TestCase):
    def test_only_remove_one_pause_within_submitted_audio(self):
        data = bytes(range(1, 33))
        gap = bytes(4410 * 4)
        window = [[2, 4, 100000]]

        def matches(raw):
            return check_pressure(raw, data, 'pause', window)[0]

        self.assertTrue(matches(data[:12] + gap + data[12:]))
        self.assertFalse(matches(data[:20] + gap + data[20:]))
        self.assertFalse(matches(data[:12] + gap + data[16:]))
        self.assertFalse(matches(data[:12] + gap + data[12:20] + bytes(4) + data[20:]))
        self.assertFalse(matches(data))

    def test_stall_cannot_be_treated_as_a_pause(self):
        data = bytes(range(1, 33))
        stops = [[2, 4, 6000]] * 3
        actual = data[:12] + bytes(4) + data[12:]
        self.assertEqual(check_pressure(actual, data, 'stall', stops), (False, [[3, 1]]))


class GapLocationTest(unittest.TestCase):
    def test_subtract_prior_silence_and_distinguish_interior_from_boundary(self):
        events = [['W', 1, 2, 12], ['C', 4, 6, 12], ['W', 7, 8, 24]]
        first, second = locate_gaps(events, [[9, 5], [17, 4]], [[6, 12, 6100]])
        self.assertFalse(first['boundary'])
        self.assertEqual(second['frame'], 12)
        self.assertTrue(second['boundary'] and second['afterStop'])
        self.assertEqual(second['events'], events)

    def test_reject_gap_after_last_write(self):
        with self.assertRaises(ValueError):
            locate_gaps([['W', 0, 1, 12]], [[12, 5]], [])

    def test_server_bound_ignores_local_write_index_and_stale_read(self):
        events = [
            ['W', 10, 15, 24, 6, 8, -1, 1, 1, 1, 8, 4, 20],
            ['C', 21, 22, 24, 6, 12, -1, 0, 0, 1, 0, 2, -1],
            ['C', 24, 25, 24, 6, 16, -1, 0, 1, 1, 4, 1, -1],
        ]
        result = service_bounds(events, 12)
        self.assertEqual(result['upperUs'], 20)
        self.assertEqual(result['resume'], events[-1])
        events[0][-1] = -1
        self.assertEqual(service_bounds(events, 12)['upperUs'], 25)
        events[0][-1] = 9
        with self.assertRaises(ValueError):
            service_bounds(events, 12)

    def test_underrun_requires_matching_cursor_duration_and_valid_reply(self):
        rows = [
            ['W', 1, 2, 12, 0, 0, -1, 1, 1, 1, 0, 0, 6, 4, 0, 0, 1],
            ['C', 7, 9, 12, 8, 12, -1, 0, 0, 1, 2, 1, -1, -1, 0, 0, 0],
            ['W', 10, 15, 24, 8, 12, -1, 1, 0, 1, 2, 1, 25, 21, 12, 4, 0],
            ['C', 25, 26, 24, 12, 20, -1, 1, 1, 1, 8, 1, -1, -1, 0, 0, 0],
        ]
        gap, = locate_gaps(rows, [[12, 4]], [])
        self.assertEqual(gap_evidence(gap), dict(emptyBeforeWrite=True,
                         exactAtReply=True, resumedHere=True, sampleDelayUs=11))
        for column, value in [(13, 26), (14, 13), (15, 3), (16, 1)]:
            saved = rows[2][column]
            rows[2][column] = value
            self.assertFalse(gap_evidence(gap)['exactAtReply'])
            rows[2][column] = saved


    def test_distinguish_queued_delay_from_late_call_and_reply(self):
        events = [
            ['W', 1, 2, 12, 0, 0, -1, 0, 1, 1, 0, 0, 5, 4, 0, 0, 1],
            ['W', 10, 11, 18, 0, 0, -1, 0, 1, 1, 0, 0, 12, 11, 0, 0, 1],
            ['W', 14, 40, 24, 8, 18, -1, 1, 0, 1, 2, 1, 43, 39, 18, 4, 0],
            ['W', 55, 56, 32, 12, 27, -1, 1, 1, 1, 9, 1, 59, 58, 27, 9, 1],
        ]
        gap, = locate_gaps(events, [[18, 4]], [])
        self.assertEqual(write_intervals(gap), dict(betweenUs=3, writeUs=26, afterUs=-1))
        marks = [[0, 12, 3, 8], [1, 18, 15, 39], [2, 24, 41, 52]]
        result = stage_report(events, marks, [gap])
        self.assertEqual([row['gap'] for row in result], [0, 4, 0])
        refill = events[:3] + [['C', 42, 43, 24]] + events[3:]
        windows = [gap, dict(frame=24, silence=5), dict(frame=27, silence=1)]
        queued = stage_report(refill, marks, windows)[1]
        self.assertEqual(queued['refill'], 6)
        self.assertEqual(queued['secondary'], [24])
        with self.assertRaises(ValueError):
            stage_report(events, marks[:-1], [gap])
        marks[1][2] = 13
        with self.assertRaises(ValueError):
            stage_report(events, marks, [gap])
