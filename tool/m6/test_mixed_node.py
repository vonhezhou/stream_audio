"""Replay the archived 384 ms fixture, including failures invisible in Dart."""
import json
from pathlib import Path
import unittest

from run_fixed_stalls import launch_overlap
from sequence_timing import correlate, loss_handoff, node_clock, read_trace


class MixedNodeTest(unittest.TestCase):
    def test_leading_missing_tags_fail_without_claiming_exact_silence(self):
        first = 'PCM_NODE 0 1000 480'
        last = 'PCM_NODE 480 11000 480 120:240:240'
        node = node_clock([first, last], 10000, [])
        self.assertFalse(node['continuous'])
        self.assertEqual((node['missingPrefixFrames'], node['taggedFrames']), (240, 240))
        self.assertNotIn('replacements', node)
        self.assertEqual(node['zeroFrames'], 0)
        with self.assertRaisesRegex(ValueError, 'prefix'):
            node_clock([last], 10000, [])
        with self.assertRaisesRegex(ValueError, 'boundary'):
            node_clock([first, last], 10000, [dict(positionUs=5000)])

    def test_launch_offsets_preserve_concurrency_and_failed_prefix(self):
        root = Path(__file__).parent / 'results/2026-12-21/launch-offset'
        failures = []
        for name in ['1-stagger', '2-control', '3-stagger']:
            group = root/name
            result = launch_overlap(group)
            # 用首尾内容标签确认实际重叠，不把进程同时存活算作并行播放。
            self.assertGreater(result['overlapUs'], 8000000)
            if name == '2-control':
                self.assertLess(result['launchOffsetsUs'][-1], 10000)
                self.assertGreater(result['overlapUs'], 12000000)
            else:
                self.assertGreaterEqual(result['launchOffsetsUs'][-1], 4000000)
                self.assertGreater(result['contentOffsetsUs'][-1], 3800000)
            for directory in group.glob('control-*-0'):
                events, lines = read_trace(directory)
                report = correlate(events, lines)
                self.assertEqual(report['gaps'], 0)
                if report['node']['continuous']:
                    continue
                pid = events[0]['pid']
                failures.append(pid)
                self.assertEqual(report['node']['missingPrefixFrames'], 1536)
                self.assertEqual(report['node']['taggedFrames'], 606720)
                handoff, = report['lossHandoff']
                self.assertIsNone(handoff['minLeadUs'])
                playing, = [int(line.split()[3]) for line in lines
                            if line.startswith('PCM_TIMING playing 0 ')]
                self.assertLess(handoff['returnByUs'], playing)
                errors = [e for e in json.loads((root/'system.json').read_text())
                          if e['pid'] == pid and e.get('overload')]
                self.assertEqual([e['frame'] for e in errors], [2048, 3072])
                for source in ['main', 'pcm']:
                    span, = report['fineDelays'][source]
                    self.assertLess(span[0], errors[0]['recordUs'])
                    self.assertGreater(span[1], errors[0]['recordUs'])
        self.assertEqual(failures, [97886])

    def test_node_span_uses_content_tags_instead_of_tap_padding(self):
        lines = ['PCM_NODE 0 10000 480', 'PCM_NODE 480 20000 480 240:0:240',
                 'PCM_NODE 960 30000 480 0:240:240', 'PCM_NODE 1440 40000 480']
        result = node_clock(lines, 10000, [], measure_span=True)
        self.assertEqual(result['contentSpanUs'], [25000, 35000])
        for invalid in (-1, 19999, 20000):
            lines[2] = f'PCM_NODE 960 {invalid} 480 0:240:240'
            with self.assertRaisesRegex(ValueError, 'host clock'):
                node_clock(lines, 10000, [], measure_span=True)

    def test_gap_time_uses_actual_silent_frames_across_tap_buffers(self):
        lines = ['PCM_NODE 0 10000 480 0:0:240', 'PCM_NODE 480 20000 480',
                 'PCM_NODE 960 30000 480 240:1200:240']
        loss, = node_clock(lines, 30000, [], measure_span=True)['replacements']
        self.assertEqual(loss['hostSpanUs'], [15000, 35000])
        self.assertEqual(loss['frames'], 960)
        # 缺口从新块起点开始，前一块外推时间与真实读数可有微小误差。
        lines = ['PCM_NODE 0 10000 480 0:0:480', 'PCM_NODE 480 20002 480 240:720:240']
        loss, = node_clock(lines, 20000, [], measure_span=True)['replacements']
        self.assertEqual(loss['hostSpanUs'], [20002, 25002])
        with self.assertRaisesRegex(ValueError, 'host clock'):
            node_clock([lines[0], lines[1].replace('20002', '-1')], 20000, [], measure_span=True)

    def test_loss_bounds_use_adjacent_calls_and_exclude_touching_ranges(self):
        lines = [
            'PCM_BLOCK mp3 0 8 1 2 3', 'PCM_BLOCK adts 0 8 4 5 6',
            'PCM_RENDER 0 2 7 15 16 17', 'PCM_RENDER 2 2 8 20 21 22',
            'PCM_RENDER 4 4 12 25 26 27',
        ]
        head, middle, cross, tail = loss_handoff(lines, [
            dict(first=0, frames=1), dict(first=2, frames=2),
            dict(first=3, frames=2), dict(first=4, frames=4)])
        self.assertIsNone(head['minLeadUs'])
        self.assertEqual((middle['scheduledBuffers'], middle['codecs']), (1, ['mp3']))
        self.assertEqual((middle['returnByUs'], middle['minLeadUs']), (12, 3))
        self.assertEqual((cross['scheduledBuffers'], cross['decodedBlocks']), (2, 2))
        self.assertIsNone(tail['returnByUs'])
        with self.assertRaises(ValueError):
            loss_handoff(lines, [dict(first=7, frames=2)])

    def test_fine_timing_captures_shared_stalls_after_submission(self):
        root = Path(__file__).parent / 'results/2026-12-21/fine-node'
        system = json.loads((root/'system.json').read_text())
        observed = set()
        paths = list(root.rglob('exit-code'))
        self.assertEqual(len(paths), 10)
        for path in paths:
            events, lines = read_trace(path.parent)
            pid = events[0]['pid']
            report = correlate(events, lines)
            self.assertEqual((int(path.read_text()), report['gaps']), (0, 0))
            if report['node']['continuous']:
                self.assertNotIn('lossHandoff', report)
                continue
            observed.add(pid)
            handoff, = report['lossHandoff']
            self.assertLessEqual(handoff['lastReadEntryUs'], handoff['lastScheduleEntryUs'])
            self.assertGreater(handoff['minLeadUs'], 0)
            loss, = report['node']['replacements']
            rows = [r for r in system if r['pid'] == pid]
            io = [r for r in rows if 'frame' in r]
            self.assertEqual([r['frame']-loss['sample'] for r in io], [512, loss['frames']])
            main, = report['fineDelays']['main']
            pcm, = report['fineDelays']['pcm']
            begin, end = max(main[0], pcm[0]), min(main[1], pcm[1])
            self.assertLess(begin, io[0]['recordUs'])
            self.assertLess(io[0]['recordUs'], end)
            if path.parent.name == 'pause-0':
                pause = json.loads((path.parent/'pause.json').read_text())
                self.assertEqual(pause['pid'], pid)
                self.assertLessEqual(begin, pause['beginUs'])
                self.assertGreaterEqual(end, pause['endUs'])
            else:
                diag, = [r for r in rows if 'reportUs' in r]
                self.assertTrue(diag['voiceIO'])
                self.assertLess(diag['reportUs'], io[0]['recordUs'])
                self.assertGreater(diag['recordUs'], io[-1]['recordUs'])
        self.assertEqual(observed, {97087, 97088, 97347})

    def test_system_report_start_and_log_write_have_different_controls(self):
        # 使用内部报告时刻。若误用写出时刻，五个起播前的事件将被计入播放期。
        root = Path(__file__).parent / 'results/2026-12-21'
        rows = [row for folder in ('fine-node', 'launch-offset')
                for row in json.loads((root/folder/'system.json').read_text())]
        diagnostics = {r['pid']: r for r in rows if 'reportUs' in r}
        self.assertEqual(len(diagnostics), 28)
        seen, after, loss, unobserved, straddling = set(), set(), set(), set(), set()
        for folder in ('long-node', 'tap-compare', 'fine-node', 'launch-offset'):
            for path in (root/folder).rglob('exit-code'):
                events, lines = read_trace(path.parent)
                pid = events[0]['pid']
                self.assertNotIn(pid, seen)
                seen.add(pid)
                node = correlate(events, lines).get('node')
                if node is None:
                    unobserved.add(pid)
                elif node.get('missingPrefixFrames') or node.get('replacements'):
                    loss.add(pid)
                playing, = [int(line.split()[3]) for line in lines
                            if line.startswith('PCM_TIMING playing 0 ')]
                if pid not in diagnostics:
                    continue
                diag = diagnostics[pid]
                self.assertTrue(diag['voiceIO'])
                if diag['reportUs'] < playing:
                    if diag['recordUs'] > playing:
                        straddling.add(pid)
                    continue
                after.add(pid)
                frames = [r['frame'] for r in rows if r['pid'] == pid and 'frame' in r
                          and diag['reportUs'] <= r['recordUs'] <= diag['recordUs']]
                self.assertEqual(len(frames), 2)
        self.assertEqual(len(seen), 46)
        self.assertTrue(diagnostics.keys() <= seen)
        self.assertEqual((len(unobserved), len(after)), (12, 11))
        self.assertEqual(after & unobserved, {95565, 95566})
        self.assertEqual(straddling, {42898, 43235, 95567, 95893, 97086})
        # 单独暂停的阳性对照也缺帧，但没有同类报告。这里只核对这批存档的交集。
        self.assertEqual(loss, (after - unobserved) | {97347})

    def test_output_format_probe_separates_preparation_from_playback(self):
        base = Path(__file__).parent / 'results/2026-12-21'
        for folder in ('output-preparation', 'output-reverse', 'output-immediate'):
            root = base / folder
            rows = json.loads((root/'system.json').read_text())
            status = dict(s.split() for s in (root/'status').read_text().splitlines())
            trials = (('query-1', 'direct-1', 'direct-2', 'query-2')
                      if folder == 'output-immediate' else ('direct', 'wait', 'format'))
            for trial in trials:
                mode = trial.split('-')[0]
                overlap = launch_overlap(root/trial)
                self.assertGreater(overlap['overlapUs'], 12_000_000)
                delayed = mode in ('wait', 'format')
                for latency in overlap['launchToPlayingUs']:
                    self.assertEqual(latency >= 10_000_000, delayed)
                failed = False
                for path in (root/trial).glob('*/exit-code'):
                    events, lines = read_trace(path.parent)
                    start = events[0]
                    report = correlate(events, lines)
                    self.assertEqual((int(path.read_text()), report['gaps']), (0, 0))
                    self.assertEqual(start['preparation'], mode)
                    self.assertEqual(start['elapsedUs'] >= 10_000_000, delayed)
                    self.assertEqual(start.get('outputRate'), 48000 if mode in ('format', 'query') else None)
                    playing, = [int(line.split()[3]) for line in lines
                                if line.startswith('PCM_TIMING playing 0 ')]
                    pid = start['pid']
                    records = [r for r in rows if r['pid'] == pid]
                    node = report['node']
                    failed |= not node['continuous']
                    for loss in node.get('replacements', []):
                        diag, = [r for r in records if 'reportUs' in r]
                        self.assertGreater(diag['reportUs'], playing)
                        self.assertEqual(loss['frames'], {4445: 2048, 4446: 1536,
                                                         5295: 2560, 5296: 2560,
                                                         6533: 2048, 6534: 2560}[pid])
                        frames = [r['frame'] for r in records if 'frame' in r and
                                  diag['reportUs'] <= r['recordUs'] <= diag['recordUs']]
                        self.assertEqual(frames, [loss['sample']+512, loss['sample']+loss['frames']])
                    if pid == 6210:
                        # 系统报告落在 playing 之后，第二条帧号恰好为首个内容标签。
                        diag, = [r for r in records if 'reportUs' in r]
                        self.assertGreater(diag['reportUs'], playing)
                        self.assertEqual([r['frame'] for r in records if 'frame' in r], [1024, 2048])
                        first = next(l for l in lines if l.startswith('PCM_NODE '))
                        self.assertEqual(first.split()[4], '2048:0:2752')
                        self.assertTrue(node['continuous'])
                    if mode == 'format':
                        diag, = [r for r in records if 'reportUs' in r]
                        self.assertLess(diag['reportUs'], playing - 9_000_000)
                        self.assertTrue(node['continuous'])
                self.assertEqual(int(status[trial]), int(failed))

    def test_tap_controls_cannot_claim_frame_continuity(self):
        root = Path(__file__).parent / 'results/2026-12-21/long-node/control/control-1-0'
        events, lines = read_trace(root)
        stripped = [line for line in lines if not line.startswith('PCM_NODE')]
        for mode, count in [('off', 0), ('count', 129)]:
            events[0]['tapMode'] = mode
            marker = f'PCM_TAP {mode} {count}'
            report = correlate(events, stripped + [marker])
            self.assertNotIn('node', report)
            self.assertEqual(report['tap'], dict(mode=mode, callbacks=count))
            for invalid in [stripped, lines + [marker], stripped + ['PCM_TAP full 129'],
                            stripped + [f'PCM_TAP {mode} {int(not count)}']]:
                with self.assertRaises(ValueError):
                    correlate(events, invalid)
        events[0]['tapMode'] = 'full'
        with self.assertRaisesRegex(ValueError, 'Missing tap buffers'):
            correlate(events, lines + ['PCM_TAP full 128'])

    def test_same_binary_controls_keep_io_and_content_verdicts_separate(self):
        root = Path(__file__).parent / 'results/2026-12-21/tap-compare'
        summary = json.loads((root / 'summary.json').read_text())
        errors = json.loads((root / 'io.json').read_text())
        self.assertEqual(len({r['pid'] for r in summary}), 18)
        missed = set()
        for row in summary:
            directory = root / row['trial']
            events, lines = read_trace(directory)
            report = correlate(events, lines)
            self.assertEqual(row['pid'], events[0]['pid'])
            self.assertEqual(report['gaps'], row['gaps'])
            self.assertEqual(report['tap']['callbacks'], row['tapCallbacks'])
            peak = report['render']['maxCallbackExcess']
            self.assertEqual(peak['excessUs'], row['excessUs'])
            mode = report['tap']['mode']
            if mode != 'full':
                self.assertNotIn('node', report)
                self.assertIsNone(row['continuous'])
                continue
            node = report['node']
            self.assertEqual(node['continuous'], row['continuous'])
            self.assertEqual(node['zeroFrames'], row['zeroFrames'])
            for loss in node.get('replacements', []):
                frames = [r['frame'] for r in errors if r['reporterID'] >> 32 == row['pid']]
                self.assertIn(loss['sample'] + 512, frames)
                self.assertIn(loss['sample'] + loss['frames'], frames)
                if not peak['first'] <= loss['first'] < peak['first'] + peak['frames']:
                    missed.add(row['pid'])
        # 50 ms 的调度块覆盖了大部分缺口，回调间隔不能取代帧号检查。
        self.assertIn(95894, missed)

    def test_overload_and_decoder_starvation_have_different_frame_signatures(self):
        root = Path(__file__).parent / 'results/2026-12-21/long-node'
        rows = json.loads((root / 'overload.json').read_text())
        reports = sorted(root.glob('*/*/timing.json'))
        self.assertEqual(len(reports), 9)
        affected = set()
        for path in reports:
            with self.subTest(path=path):
                events, lines = read_trace(path.parent)
                report = correlate(events, lines)
                node = report['node']
                self.assertEqual(node, json.loads(path.read_text())['node'])
                self.assertEqual(node['frames'], 608256)
                self.assertEqual(node['unobservedFrames'], 0)
                status = int((path.parent / 'exit-code').read_text())
                if report['gaps']:
                    self.assertEqual((status, report['gaps']), (1, 5))
                    self.assertEqual(sum(g['node']['zeros'] for g in report['details']), 18944)
                    self.assertEqual(node['outsideGaps'], [])
                    self.assertNotIn('replacements', node)
                    continue
                self.assertEqual(status, 0)
                # 仅对本次存档交叉核对高位、帧区间和显式超载事件。
                pid = events[0]['pid']
                matches = [r for r in rows if r['reporterID'] >> 32 == pid]
                if not matches:
                    self.assertTrue(node['continuous'])
                    continue
                affected.add(pid)
                self.assertTrue(any(r['explicitOverload'] for r in matches))
                self.assertFalse(node['continuous'])
                lost, = node['replacements']
                self.assertEqual(node['frames']-node['taggedFrames'], lost['frames'])
                self.assertEqual([r['frame']-lost['sample'] for r in matches],
                                 [512, lost['frames']])
                self.assertEqual([r['lateness'] for r in matches], [1, lost['frames']-512])
                blocks = [list(map(int, l.split()[1:5])) for l in lines
                          if l.startswith('PCM_RENDER ')]
                start = lost['first']
                # 此批四个缺口的首帧均落在回调间隔超出内容时长最多的块。
                peak = report['render']['maxCallbackExcess']
                self.assertLessEqual(peak['first'], start)
                self.assertLess(start, peak['first'] + peak['frames'])
                self.assertEqual(peak['excessUs'], peak['intervalUs'] -
                                 round(peak['frames'] * 1000000 / 48000))
                end = start + lost['frames']
                touched = [b for b in blocks if b[0] < end and b[0]+b[1] > start]
                previous = max(b[3] for b in blocks if b[0]+b[1] <= start)
                self.assertLess(max(b[2] for b in touched), previous)
        self.assertEqual(len(affected), 4)
