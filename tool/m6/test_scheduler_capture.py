from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

from compare_scheduler_capture import analyze, window_intervals, write_intervals
from run_scheduler import CAPTURE_LIMIT, collect_boundary, launch_piped, save_captures, scheduler, summarize
from scheduler_power import overlap_state
from scheduler_overlap import activity_points, common_intervals, compare, inside
from sequence_timing import correlate, read_trace


class PipeCaptureTest(unittest.TestCase):
    def test_activity_excludes_timer_edges_and_repeated_snapshot_fields(self):
        points = activity_points(
            [dict(phase='delivery', receivedUs=16, returnedUs=17, listenUs=20)],
            ['PCM_BLOCK oggOpus 0 128 9 10 11', 'PCM_SEND playing 0 12 13',
             'PCM_TIMING playing 0 15 18 14 0', 'PCM_TIMING buffering 0 21 22 14 19'])
        self.assertEqual(inside(points, 10, 20),
                         dict(decoder=[], main=[11, 12, 13, 18, 19], pcm=[14, 15], dart=[16, 17]))

    def test_parallel_streams_and_overflow_preserve_raw_evidence(self):
        with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(6) as pool:
            root = Path(tmp)
            writer = """
import os, sys
index = int(os.environ['INDEX'])
sys.stderr.buffer.write(bytes([index+1]) * int(os.environ['LENGTH']))
sys.stdout.buffer.write(bytes([index+4]) * 131072)
"""
            for extra in (0, 1):
                paths = {}
                children = []
                sizes = {}
                for i in range(3):
                    directory = root/str(i)
                    directory.mkdir(exist_ok=True)
                    length = CAPTURE_LIMIT+extra if i == 1 else 131072
                    env = dict(os.environ, INDEX=str(i), LENGTH=str(length))
                    children.append(launch_piped([sys.executable, '-c', writer], env, directory, pool, paths))
                    sizes[f'{i}/stderr.log'] = length
                    sizes[f'{i}/playback.jsonl'] = 131072
                for child in children:
                    self.assertEqual(child.wait(timeout=10), 0)
                if extra:
                    with self.assertRaisesRegex(ValueError, 'exceeded RAM budget'):
                        save_captures(root, paths, 'capture.json')
                else:
                    save_captures(root, paths, 'capture.json')
                self.assertEqual(json.loads((root/'capture.json').read_text()), sizes)
                for name, length in sizes.items():
                    value = int(name[0]) + (1 if name.endswith('.log') else 4)
                    self.assertEqual((root/name).read_bytes(), bytes([value])*length)


class CaptureAlignmentTest(unittest.TestCase):
    def test_repeated_position_selects_original_send_and_distinct_admissions(self):
        events = [dict(phase='delivery', positionUs=1000, returnedUs=us, listenUs=us+delay)
                  for us, delay in ((30, 5), (80, 21000))]
        send = 'PCM_SEND playing 1000 70 90'
        lines = ['PCM_SEND playing 1000 20 40', send, 'PCM_SLOW 100 20100 '+send,
                 'PCM_TIMING playing 2000 22000 22003 1000 1012',
                 'PCM_TIMING playing 3000 23000 23003 1000 1012',
                 'PCM_TIMING playing 4000 24000 24003 20100 20200']
        span, = write_intervals(events, lines)
        self.assertEqual(span['witnessedAdmissionsUs'], [1000])
        self.assertEqual(span['handlerReturnMinusBeginUs'], -20)
        self.assertEqual(span['listenerMinusEndUs'], 980)
        with self.assertRaisesRegex(ValueError, 'Ambiguous send'):
            write_intervals(events, [send, *lines[1:]])
        with self.assertRaisesRegex(ValueError, 'before sink returned'):
            write_intervals(events, [*lines[:2], 'PCM_SLOW 89 20089 '+send])

    def test_capture_comparison_preserves_failure_and_all_stream_sizes(self):
        root = Path(__file__).parent/'results/2026-12-22'
        pipes = root/'mixed-delivery-pipes'
        archived = json.loads((pipes/'comparison.json').read_text())
        for name, folder in [('files', root/'mixed-delivery-long'), ('pipes', pipes)]:
            result = analyze(folder, name == 'pipes')
            self.assertEqual(json.loads(json.dumps(result)), archived[name])
            self.assertEqual(len(result['streamBytes']), 6)
            for mode, r in result['reports'].items():
                self.assertEqual(r['exitCode'], int(mode == 650))
                self.assertEqual(r['gaps'], 9 if mode == 650 else 0)
                self.assertEqual(r['gaps'], r['injectedGaps'])
        with self.assertRaisesRegex(ValueError, 'direct file'):
            analyze(pipes, False)

    def test_timer_intersections_do_not_join_across_callbacks(self):
        traces = [[(1, 151), (151, 301)], [(51, 251)], [(1, 301)]]
        self.assertEqual(common_intervals(traces, 100), [(51, 151), (151, 251)])
        self.assertEqual(common_intervals(traces, 101), [])
        self.assertEqual(common_intervals([*traces, []], 100), [])
        with self.assertRaises(ValueError):
            common_intervals([[(1, 151), (150, 301)]], 100)

    def test_cpu_parallel_run_matches_measured_stalls_without_hiding_underruns(self):
        root = Path(__file__).parent/'results/2026-12-22/main-cpu/parallel'
        self.assertEqual(int((root/'command-exit.txt').read_text()), 1)
        self.assertEqual(compare(root), [])
        changes = json.loads((root/'power.json').read_text())['nap']
        sizes = json.loads((root/'capture.json').read_text())
        self.assertLessEqual(max(sizes.values()), CAPTURE_LIMIT)
        for mode in (0, 200, 650):
            directory = root/str(mode)
            events, lines = read_trace(directory)
            start = events[0]
            self.assertEqual((start['stallMs'], start['busyStall'], start['batches']), (mode, False, 5760))
            self.assertEqual(int((directory/'exit-code').read_text()), int(mode == 650))
            report = correlate(events, lines)
            windows = report.get('observedStalls', [])
            self.assertEqual(len(windows), 36 if mode else 0)
            self.assertEqual(len(report['mainCpu']), len(windows))
            self.assertEqual(report['gaps'], 36 if mode == 650 else 0)
            self.assertEqual(report['playbackFailed'], mode == 650)
            states = [row for row in changes if row['pid'] == start['pid']]
            for sample, window in zip(report['mainCpu'], windows):
                begin, end = sample['startUs'], sample['endUs']
                self.assertLessEqual(begin, window['startUs'])
                self.assertGreaterEqual(end, window['endUs'])
                self.assertIs(overlap_state(states, begin, end), False)
                count = sum(window['startUs'] <= g['epochUs'] < window['endUs'] for g in report['details'])
                self.assertEqual(count, int(mode == 650))

    def test_cross_process_overlap_survives_interrupted_outputs(self):
        root = Path(__file__).parent/'results/2026-12-22'
        failed = root/'mixed-window-5760'
        result = compare(failed)
        self.assertEqual(json.loads(json.dumps(result)), json.loads((failed/'overlap.json').read_text()))
        self.assertEqual(result[0]['durationUs'], 1326700)
        self.assertEqual(result[0]['stallModes'], [])
        self.assertEqual(compare(root/'mixed-window-1440'), [])

    def test_collect_timeout_uses_last_output_and_needs_matching_send(self):
        events = [dict(phase='start', segmentUs=384000), dict(phase='clockReset', completed=1)]
        stop = dict(completed=1, opens=2, positionUs=350000, epochUs=1000)
        lines = ['PCM_TIMING buffering 0 1 2 0 0',
                 'PCM_TIMING playing 384000 11 12 0 0', 'PCM_SEND playing 384000 13 14',
                 'PCM_SEND completed 384000 20 21', 'PCM_TIMING buffering 0 30 31 0 0',
                 'PCM_TIMING playing 384000 900 1050 0 0', 'PCM_SEND playing 384000 1060 1070']
        self.assertEqual(collect_boundary(events, lines, stop),
                         dict(segment=2, output=2, positionUs=384000, nativeMinusInterruptUs=-100,
                              mainMinusInterruptUs=50, sendMinusInterruptUs=60))
        self.assertIsNone(collect_boundary(events, lines[:-1], stop))
        self.assertIsNone(collect_boundary(events[:1], lines, stop))
        reordered = lines[:3] + [lines[4], lines[3]] + lines[5:]
        self.assertIsNone(collect_boundary(events, reordered, stop))
        lines[3] = 'PCM_SEND completed 123 20 21'
        self.assertIsNone(collect_boundary(events, lines, stop))

    def test_interruptions_do_not_hide_another_process_or_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/'observer.json').write_text('[]')
            for mode in (0, 200, 650):
                d = root/str(mode)
                d.mkdir()
                (d/'exit-code').write_text('1')
                (d/'stderr.log').write_text('')
                events = [dict(phase='start'), dict(phase='gap', epochUs=1),
                          dict(phase='interrupted', epochUs=2, gaps=1),
                          dict(phase='playbackError', error='deadline'), dict(phase='failed')]
                (d/'playback.jsonl').write_text('\n'.join(map(json.dumps, events)))
            self.assertEqual(summarize(root), 1)
            last = json.loads((root/'650/timing.json').read_text())
            self.assertTrue(last['playbackFailed'])
            self.assertEqual(last['error'], 'deadline')
            self.assertEqual(last['details'], [])
            self.assertEqual(last['observedGaps'][0]['epochUs'], 1)

    def test_shorter_archive_cannot_validate_extended_run(self):
        root = Path(__file__).parent/'results/2026-12-22/mixed-window-1440'
        with self.assertRaisesRegex(ValueError, 'Unexpected timing build'):
            analyze(root, True, requests=5760)
        result = json.loads(json.dumps(analyze(root, True)))
        self.assertEqual(result, json.loads((root/'comparison.json').read_text()))

    def test_timer_interval_can_overlap_window_wait_and_stall_without_being_idle(self):
        report = dict(windowEncodeUs=[[100, 120], [190, 205]],
                      windowDeliveryUs=[[120, 135], [205, 210]],
                      observedStalls=[dict(startUs=180, endUs=200)],
                      details=[dict(epochUs=120), dict(epochUs=200)])
        lines = ['PCM_DELAY main 120 200', 'PCM_SEND playing 0 120 121',
                 'PCM_BLOCK 1 160 200']
        interval, = window_intervals(report, lines)['mainIntervals']
        self.assertEqual(interval, dict(startUs=120, endUs=200, stallOverlapsUs=[20],
                                        encodeOverlapsUs=[10], pendingOverlapsUs=[15],
                                        activityPoints=2, gaps=1))
        report['windowDeliveryUs'].pop()
        with self.assertRaisesRegex(ValueError, 'window delivery'):
            window_intervals(report, lines)

    def test_mixed_window_capture_separates_encoding_from_injection(self):
        root = Path(__file__).parent/'results/2026-12-22/mixed-window'
        host = json.loads((root/'observer.json').read_text())
        for mode in (0, 200, 650):
            directory = root/str(mode)
            events, lines = read_trace(directory)
            report = correlate(events, lines)
            report['scheduler'] = scheduler(report['details'], lines, host)
            self.assertEqual(report, json.loads((directory/'timing.json').read_text()))
            intervals = window_intervals(report, lines)['mainIntervals']
            self.assertEqual(len(intervals), report['scheduler']['main'])
            for delay in intervals:
                self.assertTrue(delay['stallOverlapsUs'])
                self.assertFalse(delay['encodeOverlapsUs'] or delay['pendingOverlapsUs'])
            self.assertEqual(report['batches'], 90)
            (start, end), = report['windowEncodeUs']
            (queued, resumed), = report['windowDeliveryUs']
            self.assertEqual(end, queued)
            self.assertEqual(report['gaps'], int(mode == 650))
            self.assertEqual(int((directory/'exit-code').read_text()), int(mode == 650))
            for gap in report['details']:
                self.assertTrue(gap['duringObservedStall'])
                self.assertFalse(gap['windowAtEmptyUs'] or gap['windowPendingAtEmptyUs'])
            for line in lines:
                if line.startswith('PCM_DELAY main '):
                    begin, finish = map(int, line.split()[2:])
                    self.assertTrue(finish <= start or begin >= resumed)
                    self.assertTrue(any(begin < w['endUs'] and w['startUs'] < finish
                                        for w in report['observedStalls']))

    def test_archived_queue_activity_during_shared_writes(self):
        root = Path(__file__).parent/'results/2026-12-22/mixed-delivery-long'
        reports = analyze(root, False)['reports']
        first = [reports[m]['writesAtLeast20ms'][0] for m in (0, 200, 650)]
        left, right = max(w['beginUs'] for w in first), min(w['endUs'] for w in first)
        self.assertEqual(right-left, 74794)
        for write in first[:2]:
            self.assertLess(write['handlerReturnMinusBeginUs'], 0)
            self.assertGreater(write['listenerMinusEndUs'], 0)
            self.assertTrue(any(left < t < right for t in write['witnessedAdmissionsUs']))
