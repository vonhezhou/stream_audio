import json
from pathlib import Path
import unittest

from sequence_timing import (block_handoff, correlate, correlate_blocks, dart_replies, delivery_timing, fixed_windows,
                             handoff_trials, main_cpu, node_clock, opening_timing, read_trace, render_timing, short_admissions,
                             slow_writes, worker_timing)
from run_scheduler import scheduler
from window_controls import window_stats


class BlockHandoffTest(unittest.TestCase):
    lines = [
        'PCM_BLOCK mp3 0 4 10 20 30',
        'PCM_ACK 4 4 50 70',
        'PCM_BLOCK mp3 4 6 110 120 130',
        'PCM_NEXT mp3 4 80 85',
        'PCM_ACK 10 6 150 155',
        'PCM_BLOCK adts 0 8 12 16 160',
        'PCM_ACK 18 8 180 200',
    ]

    def test_measure_previous_write_without_joining_prefetched_successor(self):
        intervals = [dict(segment=1, offsetBytes=4), dict(segment=2, offsetBytes=0)]
        result = block_handoff(self.lines, intervals)
        self.assertEqual((result['writes'], result['adjacent']), (3, 1))
        self.assertNotIn('handoffUs', intervals[1])
        self.assertEqual(intervals[0]['handoffUs'], dict(
            readToAdmit=20, admitToReply=20, replyToAccept=10,
            acceptToWorker=5, workerToReady=25))

    def test_reject_missing_or_misattributed_acknowledgements(self):
        for i, replacement in [(1, ''), (1, 'PCM_ACK 4 2 50 70'),
                               (3, 'PCM_NEXT mp3 0 80 85'), (3, ''),
                               (3, 'PCM_NEXT mp3 4 60 85'),
                               (3, 'PCM_NEXT mp3 4 80 115'),
                               (4, 'PCM_ACK 10 6 129 155')]:
            with self.subTest(line=replacement):
                lines = self.lines.copy()
                lines[i] = replacement
                with self.assertRaisesRegex(ValueError, 'acknowledgement'):
                    block_handoff(lines, [])

    def test_dart_reply_requires_matching_decoder_and_native_clocks(self):
        rows = [dict(source=7, offset=0, length=4, receivedUs=71, acceptUs=75),
                dict(source=7, offset=4, length=6, receivedUs=156, acceptUs=157),
                dict(source=8, offset=0, length=8, receivedUs=202, acceptUs=203)]
        for i, change in [(0, dict(receivedUs=69)), (0, dict(acceptUs=81)),
                          (1, dict(source=8)), (2, dict(source=7)), (2, dict(length=6))]:
            with self.subTest(change=change):
                invalid = rows.copy()
                invalid[i] = {**invalid[i], **change}
                with self.assertRaises(ValueError):
                    block_handoff(self.lines, [], dart=invalid)
        events = [dict(phase='start', dartHandoff=True)]
        events += [dict(phase='blockReply', **row) for row in rows]
        self.assertEqual(dart_replies(events, marked=1), events[1:3])
        with self.assertRaisesRegex(ValueError, 'Dart handoff'):
            block_handoff(self.lines, [], dart=rows[:-1])

    def test_stalls_before_and_after_dart_receives_the_same_adts_write(self):
        root = Path(__file__).parent/'results/2026-12-22/dart-handoff'
        for mode in ('steady', 'prior', 'after'):
            events, lines = read_trace(root/mode)
            report = correlate(events, lines)
            self.assertEqual(report['gaps'], int(mode != 'steady'))
            self.assertEqual(report['playbackFailed'], mode != 'steady')
            self.assertEqual(int((root/mode/'exit-code').read_text()), int(mode != 'steady'))
            self.assertEqual(report['blockHandoff']['writes'], len(dart_replies(events)))
            for row in report['longReadIntervals']:
                if row['offsetBytes']:
                    self.assertEqual(sum(row['handoffUs'].values()), row['toReadyUs'])
            if mode == 'steady':
                continue
            interval, = [row for row in report['longReadIntervals'] if row['stallOverlapUs']]
            self.assertEqual((interval['segment'], interval['offsetBytes']), (5, 18432))
            stages = interval['handoffUs']
            longest = 'dartToSend' if mode == 'after' else 'admitToReply'
            self.assertEqual(max(stages, key=stages.get), longest)
            self.assertGreater(stages[longest], 500000)
            if mode == 'prior':
                events[0]['stallAfterReply'] = True
                with self.assertRaisesRegex(ValueError, 'outside the target'):
                    correlate(events, lines)

    def test_archive_preserves_failures_and_matches_stage_totals(self):
        root = Path(__file__).parent/'results/2026-12-22/block-handoff'
        for delay in (0, 200, 650):
            folder = root/str(delay)
            report = correlate(*read_trace(folder))
            self.assertEqual(report['playbackFailed'], delay == 650)
            self.assertEqual(int((folder/'exit-code').read_text()), int(delay == 650))
            chain = report['blockHandoff']
            self.assertEqual(chain['writes'], report['blocks'])
            self.assertEqual(chain['adjacent'], report['blocks']-12)
            for row in report['longReadIntervals']:
                if row['offsetBytes']:
                    self.assertEqual(sum(row['handoffUs'].values()), row['toReadyUs'])


class TimingTest(unittest.TestCase):
    def setUp(self):
        self.events = [
            dict(phase='start', mode='decoded', segmentUs=384000, batches=3,
                 requests=3, stallMs=650),
            dict(phase='stall', epochUs=1000000),
            dict(phase='gap', epochUs=1660000, positionUs=400000,
                 lastBlockUs=900000, lastAckUs=1650000, pendingBlocks=0,
                 tickAgeUs=1000, lastDelayUs=630000, delayedAtUs=1650000),
            dict(phase='drained', completed=3, positionUs=1152000, gaps=1,
                 opens=1, backwards=False, epochUs=3000000),
            dict(phase='finished'), dict(phase='failed'),
        ]
        self.lines = [
            'PCM_TIMING buffering 0 200 201 0 0',
            'PCM_TIMING playing 0 300 301 298 299',
            'PCM_TIMING buffering 400000 1500000 1655000 1020000 1650000',
            'PCM_TIMING playing 400000 1670000 1670001 1669998 1669999',
            'PCM_TIMING buffering 1152000 2500000 2500001 2100000 2100001',
        ]

    def test_cpu_samples_require_exact_timer_pairs_even_with_interleaved_writes(self):
        lines = ['PCM_DELAY main 10000 210001', 'PCM_DELAY pcm 11000 220000',
                 'PCM_CPU 10000 210001 200000 1500 230000']
        self.assertEqual(main_cpu(lines), [
            dict(startUs=10000, endUs=210001, elapsedUs=200000, threadUs=1500, processUs=230000)])
        for bad in [lines[:-1], lines + lines[-1:], lines * 2,
                    lines[:-1] + ['PCM_CPU 10000 210000 200000 1500 230000']]:
            with self.assertRaisesRegex(ValueError, 'Mismatched'):
                main_cpu(bad)

    def test_task_paging_requires_two_valid_process_samples_per_delay(self):
        delay = 'PCM_DELAY main 10000 210001'
        cpu = 'PCM_CPU 10000 210001 200000 1500 230000'
        counters = ' 120 17 9 131 20 9'
        sample, = main_cpu([delay, cpu+counters], paging=True)
        self.assertEqual(sample['taskPaging'], dict(faults=11, pageins=3, cowFaults=0))
        for bad in ['', ' 120 17 9', ' -1 -1 -1 131 20 9', ' 120 17 9 131 16 9']:
            with self.assertRaisesRegex(ValueError, 'paging'):
                main_cpu([delay, cpu+bad], paging=True)
        with self.assertRaisesRegex(ValueError, 'paging'):
            main_cpu([delay, cpu+counters])

    def test_paging_separates_unobserved_time_between_main_delays(self):
        first = ['PCM_DELAY main 10 110', 'PCM_CPU 10 110 100 1 2 30 2 4 33 3 5']
        def following(start, counts):
            return [f'PCM_DELAY main {start} 350', f'PCM_CPU {start} 350 100 1 2 {counts} 90 9 6']

        a, b = main_cpu(first + following(250, '85 9 6'), paging=True)
        self.assertNotIn('betweenDelays', a)
        self.assertEqual(b['betweenDelays'], dict(startUs=110, endUs=250,
                         taskPaging=dict(faults=52, pageins=6, cowFaults=1)))
        self.assertEqual(b['taskPaging'], dict(faults=5, pageins=0, cowFaults=0))
        consecutive = main_cpu(first + following(110, '33 3 5'), paging=True)
        self.assertNotIn('betweenDelays', consecutive[-1])
        for start, counts in [(250, '85 2 6'), (110, '34 3 5')]:
            with self.assertRaisesRegex(ValueError, 'paging'):
                main_cpu(first + following(start, counts), paging=True)

    def test_paging_windows_distinguish_stall_from_native_starvation(self):
        root = Path(__file__).parent/'results/2026-12-22/task-paging'
        for group in ('parallel/0', 'parallel/200', 'parallel/650', 'busy'):
            directory = root/group
            events, lines = read_trace(directory)
            data = correlate(events, lines)
            failed = group == 'parallel/650'
            self.assertEqual(int((directory/'exit-code').read_text()), int(failed))
            self.assertEqual(data['gaps'], int(failed))
            if group == 'parallel/0':
                self.assertEqual(data['mainCpu'], [])
                continue
            sample, = data['mainCpu']
            self.assertEqual(sample['taskPaging'], dict(faults=2, pageins=0, cowFaults=0))
            window, = data['observedStalls']
            self.assertLessEqual(sample['startUs'], window['startUs'])
            self.assertGreaterEqual(sample['endUs'], window['endUs'])
            if failed:
                gap, = data['details']
                self.assertTrue(gap['duringObservedStall'])
                self.assertEqual(gap['nextBlock']['offsetBytes'], 18432)

    def test_main_cpu_control_covers_actual_stall_and_preserves_playback(self):
        root = Path(__file__).parent/'results/2026-12-22/main-cpu'
        readings = []
        for busy, mode in enumerate(('sleep', 'busy')):
            directory = root/mode
            self.assertEqual(int((directory/'exit-code').read_text()), 0)
            events, lines = read_trace(directory)
            self.assertEqual(events[0]['busyStall'], bool(busy))
            data = correlate(events, lines)
            self.assertEqual(data['gaps'], 0)
            self.assertFalse(data['playbackFailed'])
            window, = data['observedStalls']
            sample, = data['mainCpu']
            self.assertLessEqual(sample['startUs'], window['startUs'])
            self.assertGreaterEqual(sample['endUs'], window['endUs'])
            readings.append(sample['threadUs'])
        self.assertLess(readings[0], readings[1])

    def test_short_block_phases_keep_predecoded_successor_and_pcm_admission_distinct(self):
        lines = ['PCM_BLOCK oggOpus 0 1152 1 2 10', 'PCM_ADMIT 1152 1152 15',
                 'PCM_BLOCK oggOpus 0 1152 5 20 30', 'PCM_ADMIT 2304 1152 40']
        for epoch, phase in [(4, 'beforeReady'), (5, 'toMain'), (20, 'toRead'),
                             (30, 'toAdmit'), (40, 'afterAdmit')]:
            gap = dict(positionUs=12000, epochUs=epoch)
            r = correlate_blocks(lines, 2, [gap], short_us=12000)
            self.assertEqual(gap['nextBlock']['phase'], phase)
            self.assertEqual(gap['nextBlock']['admittedUs'], 40-epoch)
            self.assertEqual(r['maxReadIntervals']['readToAdmitUs'], 10)

    def test_worker_can_initialize_during_write_but_must_finish_before_consumption(self):
        inputs = [dict(opening=dict(id=2, openSendUs=10), submitUs=100)]
        block = 'PCM_BLOCK oggOpus 0 1152 180 200 220'
        init = 'PCM_INIT 2 60 150 120 170'
        gap = dict(epochUs=130, nextBlock=dict(segment=1, offsetBytes=0))
        report = worker_timing(inputs, [init, block], [gap])
        self.assertEqual(report['pendingAtEntry'], 1)
        self.assertEqual(gap['worker']['phase'], 'nativeToWorker')
        self.assertEqual(gap['worker']['durationsUs']['remainingInitAtEntry'], 30)
        for bad in ('PCM_INIT 3 60 150 120 170', 'PCM_INIT 2 60 175 120 170',
                    'PCM_INIT 2 60 150 120 185'):
            with self.assertRaises(ValueError):
                worker_timing(inputs, [bad, block], [])

    def test_decoder_opening_pairs_ready_by_id_and_separates_open_reply(self):
        opening = dict(id=2, slot=0, readyId=2, createSendUs=2, createReplyUs=5,
                       listenSendUs=6, readyReceiveUs=9, openSendUs=10, openReplyUs=1013)
        row = dict(segment=1, allocationUs=1, submitUs=1014, opening=opening)
        line = 'PCM_OPEN 2 0 3 4 7 8 11 12'
        gap = dict(epochUs=12, nextBlock=dict(segment=1, offsetBytes=0))
        report = opening_timing([row], [line], [gap])
        self.assertEqual(gap['opening']['phase'], 'openReply')
        self.assertEqual(report['durationsUs']['openReply']['maximum'], 1001)
        self.assertEqual(report['durationsUs']['total']['p99'], 1013)
        for change in (dict(readyId=1), dict(slot=1), dict(readyReceiveUs=7)):
            with self.assertRaises(ValueError):
                opening_timing([dict(row, opening=dict(opening, **change))], [line], [])
        with self.assertRaises(ValueError):
            opening_timing([row, dict(row, segment=2)], [line, line], [])
        with self.assertRaises(ValueError):
            opening_timing([row], [], [])

    def test_aborted_process_without_start_is_an_invalid_trace(self):
        for events in ([], self.events[1:]):
            with self.assertRaisesRegex(ValueError, 'Missing playback start'):
                correlate(events, self.lines)

    def test_node_clock_separates_zeros_from_missing_tap_time_across_buffers(self):
        gap = dict(positionUs=24000, previousPlayingPositionUs=12000)
        lines = ['PCM_NODE 10 100 1200 8:0:1152', 'PCM_NODE 1220 200 600 4:1152:576']
        report = node_clock(lines, 36000, [gap])
        self.assertEqual((report['zeroFrames'], report['unobservedFrames']), (44, 10))
        self.assertEqual(gap['node']['boundarySpacingFrames'], 576)
        self.assertEqual(gap['node']['nextSample']-gap['node']['endSample'], 55)
        self.assertEqual(report['outsideGaps'], [])
        self.assertFalse(report['continuous'])

    def test_node_clock_detects_unreported_silence_and_rejects_missing_or_replayed_tags(self):
        first = 'PCM_NODE 100 10 576 0:0:576'
        report = node_clock([first, 'PCM_NODE 676 20 600 2:576:576'], 24000, [])
        self.assertEqual(report['outsideGaps'], [dict(frame=576, zeros=2, unobserved=0)])
        self.assertTrue(node_clock([first, 'PCM_NODE 676 20 600 0:576:576'], 24000, [])['continuous'])
        for bad in ('PCM_NODE_INVALID', 'PCM_NODE 676 20 600 0:577:576',
                    'PCM_NODE 676 20 600 0:0:576', 'PCM_NODE 675 20 576 0:576:576', ''):
            with self.assertRaises(ValueError):
                node_clock([first, bad], 24000, [])

    def test_missing_tags_replaced_by_zeros_fail_even_without_empty_event(self):
        lines = ['PCM_NODE 0 10 600 0:0:576', 'PCM_NODE 600 20 552 8:608:544']
        report = node_clock(lines, 24000, [])
        self.assertFalse(report['continuous'])
        self.assertEqual(report['taggedFrames'], 1120)
        self.assertEqual(report['zeroFrames'], 32)
        self.assertEqual(report['replacements'][0]['first'], 576)
        with self.assertRaises(ValueError):
            node_clock(lines, 24000, [dict(positionUs=12500, previousPlayingPositionUs=0)])
        with self.assertRaises(ValueError):
            node_clock([lines[0], 'PCM_NODE 608 20 544 0:608:544'], 24000, [])

    def test_render_spacing_distinguishes_queue_backlog_from_close_callbacks(self):
        gap = dict(epochUs=15010, positionUs=24000, previousPlayingPositionUs=12000,
                   previousNativeToEmptyUs=50)
        for first, expected in [(3000, 0), (14950, 1)]:
            lines = [f'PCM_RENDER 0 576 1000 {first} 14955 14970',
                     'PCM_RENDER 576 576 1010 15000 15005 15020']
            report = render_timing(lines, 24000, [gap])
            self.assertEqual((report['callbacksUnder1ms'], report['dequeuesUnder1ms']), (expected, 1))
            row = gap['render']
            self.assertEqual(row['callbackSpacingUs'], 15000-first)
            self.assertEqual(row['previousCallbackToQueueUs'], 14955-first)
            self.assertEqual(row['queueSpacingUs'], 50)
            self.assertTrue(row['previousDuringPump'])

    def test_mixed_gap_inside_mp3_uses_exact_frame_despite_truncated_microseconds(self):
        # 第一块 MP3 只有 623 帧。长段不会记录短段专用的 Dart 前一事件时钟。
        gap = dict(epochUs=20010, positionUs=(55296+623)*1000000//48000,
                   previousPlayingPositionUs=1152000)
        lines = ['PCM_RENDER 0 55296 900 15000 15005 15020',
                 'PCM_RENDER 55296 623 1000 20000 20005 20020',
                 'PCM_RENDER 55919 1153 23000 50000 50005 50020',
                 'PCM_NODE 0 10 57296 0:0:55919 56047:55919:1153']
        duration = 1189000
        render_timing(lines, duration, [gap])
        report = node_clock(lines, duration, [gap])
        self.assertEqual(gap['render']['queueToEmptyUs'], 5)
        self.assertEqual(gap['node']['zeros'], 128)
        self.assertFalse(report['continuous'])
        self.assertEqual(report['outsideGaps'], [])

    def test_render_rejects_skipped_frames_reversed_clock_and_early_empty(self):
        first = 'PCM_RENDER 0 576 1 2 3 4'
        second = 'PCM_RENDER 576 576 2 4 6 7'
        for lines in ([first], [first, first], [first, 'PCM_RENDER 576 576 2 7 6 8']):
            with self.assertRaises(ValueError):
                render_timing(lines, 24000, [])
        for pos in (18000, 24000):
            with self.assertRaises(ValueError):
                render_timing([first, second], 24000, [dict(positionUs=pos, epochUs=5)])

    def test_log_write_requires_original_record_and_strict_end(self):
        source = 'PCM_SEND playing 12000 10 11'
        slow = 'PCM_SLOW 20 1020 ' + source
        gaps = [dict(epochUs=20), dict(epochUs=1020)]
        report = slow_writes([source, slow], gaps)
        self.assertEqual(report['maxWriteUs'], 1000)
        self.assertEqual(gaps[0]['writesAtEmpty'], [dict(source='PCM_SEND', startUs=0, endUs=1000)])
        self.assertEqual(gaps[1]['writesAtEmpty'], [])
        with self.assertRaises(ValueError):
            slow_writes([slow], gaps)

    def test_delivery_distinguishes_sink_overlap_and_listener_wait(self):
        lines = ['PCM_SEND playing 12000 110 130', 'PCM_SEND buffering 24000 210 230']
        events = [dict(phase='delivery', state='playing', positionUs=12000,
                       receivedUs=120, returnedUs=125, listenUs=180),
                  dict(phase='gap', previousPositionUs=12000, previousEpochUs=185, epochUs=300),
                  dict(phase='delivery', state='buffering', positionUs=24000,
                       receivedUs=240, returnedUs=250, listenUs=270)]
        gap = dict(positionUs=24000, previousMainToDartUs=85)
        delivery_timing(events, lines, [gap])
        self.assertEqual(gap['previousDelivery'], dict(
            mainToSendUs=10, sinkUs=20, sendToReceiveUs=10, handlerUs=5,
            toListenerUs=55, listenerToObservationUs=5))
        for invalid in (lines[:1], lines[::-1], [lines[0], 'PCM_SEND buffering 24000 250 260'],
                        ['PCM_SEND playing 12000 99 105', lines[1]]):
            with self.assertRaises(ValueError):
                delivery_timing(events, invalid, [gap])

    def test_mixed_boundary_precedes_intermediate_progress_and_late_request(self):
        events = [dict(phase='start', mode='decoded', segmentUs=384000, batches=3)]
        lines = ['PCM_TIMING playing 384000 100 105 0 0']
        for i, pos in enumerate([384000, 384000, 500000, 768000]):
            state = 'buffering' if i == 3 else 'playing'
            at = 110 + i*100
            lines.append(f'PCM_SEND {state} {pos} {at} {at+3}')
            if i == 3:
                events.append(dict(phase='gap', previousPositionUs=500000,
                                   previousEpochUs=330, epochUs=440))
            events.append(dict(phase='delivery', positionUs=pos, state=state,
                               receivedUs=at+4, returnedUs=at+5, listenUs=at+10))
            if i < 3:
                events.append(dict(phase='input', segment=i+1, requestUs=450,
                                   allocationUs=455, submitUs=460))
        gap = dict(positionUs=768000, epochUs=400, previousMainToDartUs=None)
        delivery_timing(events, lines, [gap])
        self.assertEqual(gap['boundaryDelivery']['listenerRelativeUs'], -280)
        self.assertEqual(gap['boundaryDelivery']['requestRelativeUs'], 50)
        self.assertEqual(gap['boundaryDelivery']['listenerToRequestUs'], 330)
        self.assertNotIn('previousDelivery', gap)
        # 段内耗尽也要关联到上一段末，不能把后继的准入误当成当前段首写。
        events[-1]['positionUs'] = gap['positionUs'] = 600000
        lines[-1] = lines[-1].replace('768000', '600000')
        del gap['boundaryDelivery']
        delivery_timing(events, lines, [gap])
        self.assertEqual(gap['boundaryDelivery']['requestedSegment'], 3)
        with self.assertRaisesRegex(ValueError, 'Missing mixed playback boundary'):
            delivery_timing(events, lines[1:], [gap])
        # 首个边界恰好耗尽，恢复通知晚于下一次请求，不能作为该请求的触发时刻。
        lines[0] = lines[0].replace('playing', 'buffering')
        lines[1] = lines[1].replace('playing', 'buffering')
        lines.insert(2, 'PCM_TIMING playing 384000 200 201 0 0')
        events[1]['state'] = 'buffering'
        events[6]['requestUs'] = 180
        delivery_timing(events, lines, [gap])
        self.assertEqual(gap['boundaryDelivery']['listenerToRequestUs'], 60)
        events[6]['requestUs'] = 109
        with self.assertRaisesRegex(ValueError, 'Invalid mixed boundary clock'):
            delivery_timing(events, lines, [gap])

    def test_mixed_archive_distinguishes_late_admission_from_late_boundary(self):
        root = Path(__file__).parent / 'results/2026-12-22/mixed-delivery'
        paths = sorted(root.glob('*/*/exit-code'))
        self.assertEqual(len(paths), 9)
        for path in paths:
            directory = path.parent
            report = correlate(*read_trace(directory))
            self.assertEqual(report, json.loads((directory/'timing.json').read_text()))
            boundaries = report['delivery']['boundaries']
            self.assertEqual(boundaries['count'], 31)
            if directory.name.startswith('control-'):
                self.assertEqual(boundaries['outsideMaxima'], boundaries['maxima'])
            else:
                # 段末等待超过一段时，当前请求的准入和下一个段末的消息均跨过停顿。
                offsets = ([1] if directory.name.startswith('full-') else
                           [0] if directory.name == 'boundary-320' else [0, 1])
                expected_segments = [n+d for n in range(3, 29, 5) for d in offsets]
                delayed = [b for b in boundaries['slow'] if b['stallOverlapUs']]
                self.assertEqual([b['segment'] for b in delayed], expected_segments)
                self.assertEqual(boundaries['outsideCount'], 31-len(expected_segments))
                for b in delayed:
                    if b['segment'] % 5 == 3:
                        self.assertGreater(b['listenerToRequestUs'], b['nativeToListenerUs'])
                    else:
                        self.assertGreater(b['nativeToListenerUs'], b['listenerToRequestUs'])
            expected = directory.name in ('boundary-430', 'boundary-650', 'full-650')
            self.assertEqual(int(path.read_text()), int(expected))
            self.assertEqual(report['gaps'], 6 if expected else 0)
            for gap in report['details']:
                self.assertTrue(gap['duringObservedStall'])
                b = gap['boundaryDelivery']
                self.assertEqual(b['nativeToListenerUs'], sum(b[k] for k in (
                    'nativeToMainUs', 'mainToSendUs', 'sendToReceiveUs', 'handlerUs', 'toListenerUs')))
                self.assertEqual(b['listenerRelativeUs'] + b['listenerToRequestUs'],
                                 b['requestRelativeUs'])
                self.assertGreater(b['requestRelativeUs'], 0)
                if directory.name == 'full-650':
                    self.assertGreater(b['listenerRelativeUs'], 0)
                    self.assertEqual(gap['nextBlock']['segment'], b['requestedSegment'] - 1)
                else:
                    self.assertLess(b['listenerRelativeUs'], 0)
                    self.assertEqual(gap['nextBlock']['segment'], b['requestedSegment'])

    def test_mixed_long_archive_keeps_uninjected_slow_handoffs_separate(self):
        root = Path(__file__).parent / 'results/2026-12-22/mixed-delivery-long'
        observer = json.loads((root/'observer.json').read_text())
        writes = []
        for mode in (0, 200, 650):
            directory = root/str(mode)
            events, lines = read_trace(directory)
            report = correlate(events, lines)
            report['scheduler'] = scheduler(report['details'], lines, observer)
            self.assertEqual(report, json.loads((directory/'timing.json').read_text()))
            self.assertEqual(int((directory/'exit-code').read_text()), int(mode == 650))
            self.assertEqual(report['gaps'], 9 if mode == 650 else 0)
            for gap in report['details']:
                self.assertTrue(gap['duringObservedStall'])
                self.assertGreater(gap['boundaryDelivery']['listenerRelativeUs'], 0)
            boundaries = report['delivery']['boundaries']
            self.assertEqual(boundaries['count'], 1438)
            outside = [b for b in boundaries['slow'] if not b['stallOverlapUs']]
            self.assertEqual([b['segment'] for b in outside], [35, 1261] if mode == 650 else [])
            slow = [line.split() for line in lines if line.startswith('PCM_SLOW ')]
            writes.append([(int(w[1]), int(w[2])) for w in slow if int(w[2])-int(w[1]) >= 70000])
            if mode == 650:
                b = outside[0]
                main = b['observedUs'] + b['nativeToMainUs']
                a, z = next((a, z) for a, z in writes[-1] if main <= a < z <= main+b['mainToSendUs'])
                self.assertEqual(z-a, 74794)
        # 仅核对实测的写入区间，不能据此推断文件系统故障。
        for intervals in writes[:2]:
            self.assertTrue(any(start < a and abs(end-z) <= 4 for start, end in intervals))

    def test_short_input_stages_require_complete_ordered_submissions(self):
        lines = ['PCM_BLOCK oggOpus 0 1152 10 11 12', 'PCM_ADMIT 1152 1152 13',
                 'PCM_BLOCK oggOpus 0 1152 40 41 42', 'PCM_ADMIT 2304 1152 43']
        inputs = [dict(segment=1, requestUs=1, allocationUs=2, submitUs=3),
                  dict(segment=2, requestUs=20, allocationUs=25, submitUs=30)]
        for epoch, phase in [(19, 'beforeRequest'), (20, 'toAllocation'), (25, 'toSubmit'),
                             (30, 'toReady'), (40, 'toMain')]:
            gap = dict(positionUs=12000, epochUs=epoch)
            correlate_blocks(lines, 2, [gap], short_us=12000, inputs=inputs)
            self.assertEqual(gap['nextBlock']['phase'], phase)
        for bad in (inputs[:1], inputs[::-1], [inputs[0], dict(inputs[1], submitUs=41)]):
            with self.assertRaisesRegex(ValueError, 'decoder input'):
                correlate_blocks(lines, 2, [], short_us=12000, inputs=bad)

    def test_short_blocks_reject_missing_duplicate_shifted_or_early_admissions(self):
        block = 'PCM_BLOCK oggOpus 0 1152 1 2 10'
        admit = 'PCM_ADMIT 1152 1152 15'
        for tail in ([], [admit, admit], ['PCM_ADMIT 1154 1152 15'],
                     ['PCM_ADMIT 1152 1150 15'], ['PCM_ADMIT 1152 1152 9']):
            with self.assertRaisesRegex(ValueError, 'PCM admission'):
                correlate_blocks([block] + tail, 1, [], short_us=12000)

    def test_block_clock_follows_pcm_offset_even_with_predecoded_successor(self):
        lines = ['PCM_BLOCK mp3 0 3550 10 11 12',
                 'PCM_BLOCK mp3 3550 33314 20 60 80',
                 'PCM_BLOCK adts 0 36864 15 16 120']
        gaps = [dict(positionUs=36979, epochUs=40), dict(positionUs=384000, epochUs=100)]
        report = correlate_blocks(lines, 2, gaps)
        self.assertEqual(report['blocks'], 3)
        self.assertEqual(report['maxReadIntervals']['toMainUs'], 40)
        self.assertEqual(report['maxReadIntervals']['boundaryUs'], 40)
        self.assertEqual(gaps[0]['nextBlock']['phase'], 'toMain')
        self.assertEqual(gaps[1]['nextBlock']['phase'], 'toRead')
        self.assertEqual(gaps[1]['nextBlock']['readyUs'], -85)

    def test_read_interval_counts_only_actual_stall_overlap(self):
        lines = ['PCM_BLOCK mp3 0 3550 10 11 12',
                 'PCM_BLOCK mp3 3550 33314 50012 140012 150012']
        stalls = [dict(startUs=1, endUs=100012), dict(startUs=160000, endUs=200000)]
        interval, = correlate_blocks(lines, 1, [], stalls)['longReadIntervals']
        self.assertEqual(interval['stallOverlapUs'], 100000)
        self.assertEqual(interval['durationUs'], 150000)
        self.assertEqual(interval['toMainUs'], 90000)
        lines[1] = 'PCM_BLOCK mp3 3550 33314 9 140012 150012'
        with self.assertRaisesRegex(ValueError, 'clock'):
            correlate_blocks(lines, 1, [], stalls)

    def test_missing_or_replayed_blocks_cannot_shift_attribution(self):
        first = 'PCM_BLOCK mp3 0 36864 10 11 12'
        with self.assertRaisesRegex(ValueError, 'Invalid decoded block'):
            correlate_blocks([first, first], 2, [])
        with self.assertRaisesRegex(ValueError, 'Incomplete trace'):
            correlate_blocks([first], 2, [])
        with self.assertRaisesRegex(ValueError, 'inside a decoded block'):
            correlate_blocks([first], 1, [dict(positionUs=2000, epochUs=20)])

    def test_matches_native_empty_even_if_dart_receives_after_stall(self):
        report = correlate(self.events, self.lines)
        self.assertTrue(report['playbackFailed'])
        gap, = report['details']
        self.assertTrue(gap['duringPlannedStall'])
        self.assertEqual(gap['emptyToMainUs'], 155000)
        self.assertEqual(gap['mainToDartUs'], 5000)
        self.assertEqual(gap['emptyToPlayingUs'], 170000)

    def test_window_control_requires_observed_mode_and_post_start_clocks(self):
        lines = ['WINDOW_MODE noRestore false', 'PCM_TIMING playing 0 1 900 1 2',
                 'PCM_TIMING playing 12000 1000 1004 3 4']
        stats = window_stats('noRestore', lines, {'details': [{}]})
        self.assertEqual(stats['maxPlayingToMainUs'], 4)
        self.assertEqual((stats['gaps'], stats['duringEncode'], stats['duringDelivery']), (1, 0, 0))
        for invalid in (lines[1:], lines + lines[:1], ['WINDOW_MODE noRestore true'] + lines[1:],
                        lines[:2], lines[:2] + ['PCM_TIMING playing 12000 1000 999 3 4']):
            with self.assertRaises(ValueError):
                window_stats('noRestore', invalid, {'details': []})

    def test_window_encoding_uses_native_empty_not_delayed_dart_delivery(self):
        lines = ['WINDOW_ENCODE 1400000 1500000', 'WINDOW_ENCODE 1500000 1510000',
                 'WINDOW_ENCODE 1659000 1661000']
        report = correlate(self.events, self.lines + lines)
        self.assertEqual(report['details'][0]['windowAtEmptyUs'], [[0, 10000]])
        self.assertEqual(len(report['windowEncodeUs']), 3)
        with self.assertRaisesRegex(ValueError, 'window encoding clock'):
            correlate(self.events, self.lines + ['WINDOW_ENCODE 1500001 1500000'])

    def test_missing_decoder_clocks_are_not_unix_epoch(self):
        self.events[2].update(lastBlockUs=0, lastAckUs=0)
        gap, = correlate(self.events, self.lines)['details']
        self.assertIsNone(gap['lastBlockRelativeToEmptyUs'])
        self.assertIsNone(gap['lastAckRelativeToEmptyUs'])

    def test_window_delivery_is_separate_from_encoding(self):
        report = correlate(self.events, self.lines + ['WINDOW_ENCODE 1490000 1500000 1503000'])
        gap, = report['details']
        self.assertEqual(gap['windowAtEmptyUs'], [])
        self.assertEqual(gap['windowPendingAtEmptyUs'], [[0, 3000]])
        with self.assertRaisesRegex(ValueError, 'window delivery clock'):
            correlate(self.events, self.lines + ['WINDOW_ENCODE 100 101 99'])

    def test_repeated_buffering_keeps_first_empty_until_recovery(self):
        duplicate = 'PCM_TIMING buffering 400000 1656000 1657000 1020000 1650000'
        report = correlate(self.events, self.lines[:3] + [duplicate] + self.lines[3:])
        self.assertEqual(report['repeatedBuffering'], 1)
        self.assertEqual(report['details'][0]['epochUs'], 1500000)
        for extra in ([duplicate.replace('400000', '401000')], [self.lines[3], duplicate]):
            with self.assertRaisesRegex(ValueError, 'gap counts disagree'):
                correlate(self.events, self.lines[:3] + extra + self.lines[3:])

    def test_rejects_missing_or_mismatched_observations(self):
        for lines in ([], self.lines[:3], self.lines[:2] + self.lines[3:],
                      [line.replace('400000', '401000') for line in self.lines]):
            with self.subTest(lines=lines), self.assertRaises(ValueError):
                correlate(self.events, lines)

    def test_fixed_windows_reject_shifted_or_incomplete_trials(self):
        events = [dict(phase='start', trigger='boundary', segmentUs=384000, stallMs=430)]
        for i in range(6):
            for phase, delta in [('stall', 0), ('wake', 430100)]:
                instant = (3 + i*5) * 384000 + delta
                events.append(dict(phase=phase, epochUs=instant, wallUs=instant,
                                   stalls=i+1, positionUs=instant, bufferedUs=384000,
                                   state='playing', marks=4+i*5, decoders=4+i*5))
        gap = dict(epochUs=1536000, positionUs=1536000)
        self.assertEqual(fixed_windows(events, [gap])[0]['emptyPositionsUs'], [1536000])
        with self.assertRaises(ValueError):
            fixed_windows(events[:-1], [])
        events[1]['positionUs'] += 1
        with self.assertRaises(ValueError):
            fixed_windows(events, [])
        events[0]['trigger'] = 'full'
        with self.assertRaises(ValueError):
            fixed_windows(events, [])

    def test_scheduler_overlaps_only_actual_empty_instant(self):
        details = [dict(epochUs=200000)]
        counts = scheduler(details, ['PCM_DELAY main 100000 200000',
                                     'PCM_DELAY pcm 150000 250000'], [[100000, 300000]])
        self.assertEqual(counts, dict(observer=1, main=1, pcm=1))
        self.assertEqual(details[0]['overlapUs'],
                         dict(main=[], pcm=[[-50000, 50000]], observer=[[-100000, 100000]]))
        with self.assertRaises(ValueError):
            scheduler(details, ['PCM_DELAY main 300000 100000'], [])

    def test_main_timer_gap_can_contain_block_delivery_or_read(self):
        lines = ['PCM_DELAY main 100000 200000', 'PCM_DELAY main 300000 400000',
                 'PCM_BLOCK mp3 0 1246 99000 100000 110000',
                 'PCM_BLOCK mp3 1246 2304 140000 150000 200000',
                 'PCM_BLOCK adts 0 2048 310000 400000 410000']
        counts = scheduler([], lines, [])
        self.assertEqual(counts['main'], 2)
        self.assertEqual(counts['mainWithBlockActivity'], [
            dict(beginUs=100000, endUs=200000, samples=2, firstUs=110000, lastUs=150000)
        ])

    def test_actual_wake_can_follow_planned_stall(self):
        self.events[0]['stallMs'] = 430
        self.events[1].update(wallUs=50000, stalls=1)
        self.events.insert(2, dict(phase='wake', epochUs=1600000, wallUs=650000, stalls=1))
        gap, = correlate(self.events, self.lines)['details']
        self.assertFalse(gap['duringPlannedStall'])
        self.assertTrue(gap['duringObservedStall'])
        self.events[2]['stalls'] = 2
        with self.assertRaises(ValueError):
            correlate(self.events, self.lines)

    def test_short_schedule_threshold_does_not_relax_long_runs(self):
        gaps = [dict(epochUs=20000), dict(epochUs=40000)]
        lines = ['PCM_DELAY main 20000 40000']
        with self.assertRaises(ValueError):
            scheduler(gaps, lines, [])
        scheduler(gaps, lines, [[10000, 30000]], threshold=20000)
        self.assertEqual(gaps[0]['overlapUs'], dict(
            main=[[0, 20000]], pcm=[], observer=[[-10000, 10000]]))
        self.assertEqual(gaps[1]['overlapUs']['main'], [])

    def test_admission_bins_exclude_prefill_and_recovery(self):
        rows = [
            ('playing', 0, 10, 11, 5),
            ('playing', 12000, 12010, 12011, 6),
            ('playing', 24000, 24010, 24011, 17510),
            ('buffering', 36000, 36010, 36011, 17510),
            ('playing', 36000, 37010, 37011, 37000),
            ('playing', 48000, 48010, 48011, 38000),
            ('playing', 60000, 60010, 60011, 47000),
        ]
        self.assertEqual(short_admissions(rows, 12000), dict(
            count=1, byMillisecond={5: 1}, outsideInterval=1))

    def test_short_boundary_can_arrive_after_native_exhaustion(self):
        self.events[0].update(mode='oggOpus', segmentUs=12000, stallMs=0)
        self.events.pop(1)
        self.events[1].update(positionUs=24000, previousEpochUs=1500020,
                              previousPositionUs=12000, previousBufferedUs=12000,
                              waitingForDecoder=False)
        self.events[2].update(positionUs=36000, marks=3, decoders=3)
        lines = ['PCM_TIMING playing 12000 1489000 1500010 1480000 1480010',
                 'PCM_TIMING buffering 24000 1500000 1500040 1480000 1480010',
                 'PCM_TIMING playing 24000 1501000 1501050 1500900 1500950']
        gap, = correlate(self.events, lines)['details']
        self.assertEqual(gap['previousDartToEmptyUs'], -20)
        self.assertEqual(gap['previousNativeToMainUs'], 11010)
        self.assertEqual(gap['previousMainToDartUs'], 10)
        self.events[1]['previousPositionUs'] = 0
        gap, = correlate(self.events, lines)['details']
        self.assertIsNone(gap['previousNativeToMainUs'])
        self.events[2]['marks'] = 2
        with self.assertRaisesRegex(ValueError, 'lost marks'):
            correlate(self.events, lines)

    def test_handoff_distinguishes_read_from_ready_and_validates_target(self):
        events = [dict(trigger='adts', phase='start', segmentUs=384000, stallMs=320, batches=33)]
        lines = []
        for i in range(1, 34):
            codec = ('oggOpus', 'mp3', 'adts')[i % 3]
            time = i * 1000000
            if codec == 'mp3':
                lines.append(f'PCM_BLOCK mp3 0 31198 {time} {time} {time}')
                late = time + 1100000
                lines.append(f'PCM_BLOCK mp3 31198 5666 {time+100} {late} {late}')
            else:
                lines.append(f'PCM_BLOCK {codec} 0 36864 {time} {time} {time+400000}')
        for i in range(4, 29, 6):
            at = (i+1)*1000000 + 1
            events.extend([
                dict(phase='oggLead', epochUs=at-300000, marks=i-1, decoders=i,
                     positionUs=(i-2)*384000+110000, state='playing', bufferedUs=500000),
                dict(phase='adtsFirst', epochUs=at, marks=i-1, decoders=i+1,
                     positionUs=(i-1)*384000, bufferedUs=228979),
                dict(phase='stall', epochUs=at+1), dict(phase='wake', epochUs=at+320001)])
        gap = dict(positionUs=3*384000+324979, epochUs=5200000)
        trials = handoff_trials(events, lines, [gap])
        self.assertEqual(trials[0]['mp3ReadFrames'], 15599)
        self.assertEqual(trials[0]['emptyMinusReadUs'], [0])
        self.assertEqual(trials[1]['emptyMinusReadUs'], [])
        events[2]['decoders'] = 6
        with self.assertRaisesRegex(ValueError, 'Wrong ADTS'):
            handoff_trials(events, lines, [gap])

    def test_rejects_clock_reversal(self):
        self.events[2]['epochUs'] = 1000000
        with self.assertRaises(ValueError):
            correlate(self.events, self.lines)


if __name__ == '__main__':
    unittest.main()
