import json
from pathlib import Path
import unittest

from run_scheduler import interruption
from scheduler_gaps import diagnose, read_trace, recovery_stages, report


class GapAlignmentTest(unittest.TestCase):
    root = Path(__file__).parent/'results/2026-12-22/mixed-window-5760'

    def test_paging_keeps_native_gap_separate_from_delay_and_injection(self):
        data = report(self.root.parent/'task-paging/parallel')['runs']
        self.assertEqual(data[0]['mainCpu'], [])
        brief, = data[200]['mainCpu']
        long, = data[650]['mainCpu']
        gap, = data[650]['gaps']
        self.assertEqual(brief['gapStartsUs'], [])
        self.assertEqual(long['gapStartsUs'], [gap['epochUs']])
        self.assertTrue(gap['inStall'])
        self.assertLess(long['stallOverlapUs'], long['endUs']-long['startUs'])
        self.assertEqual(long['taskPaging']['pageins'], 0)

    def test_control_agrees_with_complete_trace_and_reports_stay_generation_scoped(self):
        data = report(self.root)
        runs = data['runs']
        control = json.loads((self.root/'200/timing.json').read_text())
        for key in ('positionUs', 'epochUs', 'nextBlock', 'emptyToPlayingUs'):
            expected = [g[key] for g in control['details']]
            actual = [g[key] for g in runs[200]['gaps']]
            if key == 'nextBlock':
                actual = [{k: v for k, v in b.items()
                           if k not in ('requestUs', 'submitUs', 'allocationUs')} for b in actual]
            self.assertEqual(actual, expected)
        self.assertEqual([g['output'] for g in runs[0]['gaps']], [1]*21 + [2]*12)
        self.assertEqual(runs[650]['terminal'], 'interrupted')
        self.assertEqual(runs[650]['marked'], 3057)
        self.assertEqual(sum(g['inStall'] for g in runs[650]['gaps']), 20)
        longest = data['intervals'][0]
        self.assertEqual(longest['nativeSpreadUs'], 76239)
        self.assertEqual(longest['dartSpreadUs'], 664)
        self.assertTrue(any(min(row['nativeAfterUs'].values()) < 0 for row in data['intervals']))

        gaps = [g for run in runs.values() for g in run['gaps']]
        self.assertEqual([g['positionUs'] for g in gaps if g['resumedOutput'] != g['output']],
                         [1159296000])
        self.assertEqual([g['positionUs'] for g in gaps if g['recovery']['partial']],
                         [1173817500])
        writes = [g['previousWrite'] for g in gaps if 'previousWrite' in g and not g['inStall']]
        self.assertEqual(len(writes), 28)
        replied = [w for w in writes if w['replyUs'] < 0]
        self.assertEqual(len(replied), 22)
        self.assertEqual(sum(w['mainDelayOverlapUs'] for w in replied), 3118459)
        for gap in gaps:
            stages = gap['recovery']
            self.assertLessEqual(0, stages['sameSegmentUs'])
            self.assertLessEqual(stages['sameSegmentUs'], stages['laterReadsUs'])
            for keys in [('firstReadUs', 'laterReadsUs'), ('toReadyUs', 'toMainUs', 'toReadUs')]:
                self.assertEqual(sum(stages[k] for k in keys) + stages['afterReadsUs'],
                                 gap['emptyToPlayingUs'])

    def test_prefetch_and_successor_do_not_extend_same_segment_wait(self):
        gap = dict(epochUs=100, emptyToPlayingUs=100, nextBlock=dict(readUs=-10))
        blocks = ['PCM_BLOCK adts 0 2 60 80 90', 'PCM_BLOCK adts 2 2 95 115 120',
                  'PCM_BLOCK oggOpus 0 2 85 91 180']
        recovery_stages([gap], blocks, None)
        self.assertEqual(gap['recovery'], dict(
            reads=2, partial=False, crossed=True, firstReadUs=0, laterReadsUs=80,
            sameSegmentUs=20, afterReadsUs=20, toReadyUs=0, toMainUs=15, toReadUs=65))

    def test_previous_write_matches_instrumented_adts_and_rejects_stale_reply(self):
        events, lines = read_trace(self.root.parent/'block-handoff/650')
        gap, = diagnose(events, lines)['gaps']
        ack, = [line for line in lines if line.startswith('PCM_ACK 165888 ')]
        admitted, replying = map(int, ack.split()[3:])
        self.assertEqual(gap['lastAdmissionUs'], admitted)
        # 回执入口和 result 内部取样之间可能跨微秒。
        self.assertLessEqual(replying, gap['lastReplyUs'])
        self.assertGreater(gap['previousWrite']['replyUs'], 0)
        self.assertEqual(gap['previousWrite']['replyToReadyUs'], 1038)
        i = next(i for i, line in enumerate(lines) if line.startswith('PCM_TIMING buffering 1728000 '))
        lines[i] = lines[i].rsplit(' ', 1)[0] + ' ' + str(admitted-1)
        self.assertNotIn('previousWrite', diagnose(events, lines)['gaps'][0])

    def test_interrupted_prefix_restarts_output_bytes_and_excludes_unmarked_tail(self):
        events, lines = read_trace(self.root.parent/'block-handoff/650')
        # 用实际逐块数据合成在三段后重开、第六段未标记时中断的顺序。
        events = [e for e in events if e['phase'] == 'input' and e['segment'] <= 6] + [
            dict(phase='clockReset', completed=3), dict(phase='interrupted', opens=2,
                 completed=4, marks=5, gaps=0, epochUs=1),
            dict(phase='playbackError', error='test'), dict(phase='failed')]
        events.insert(0, dict(phase='start', mode='decoded', segmentUs=384000, batches=12,
                              handoffTiming=True))
        trace = []
        for line in lines:
            if line.startswith('PCM_SEND completed '):
                break
            if line.startswith('PCM_ACK '):
                fields = line.split()
                end = int(fields[1])
                if end > 3*36864:
                    fields[1] = str(end-3*36864)
                trace.append(' '.join(fields))
                if end == 3*36864:
                    trace.extend(['PCM_SEND completed 1152000 1 2', 'PCM_TIMING buffering 0 3 4 0 0'])
                if end > 5*36864:
                    break
            else:
                trace.append(line)
        report = interruption(events, trace)
        self.assertTrue(report['playbackFailed'])
        handoff = report['markedHandoff']
        self.assertEqual(handoff['marked'], 5)
        self.assertEqual(handoff['writes'], sum(l.startswith('PCM_ACK ') for l in trace)-1)
        self.assertEqual(handoff['adjacent'], handoff['writes']-5)
        self.assertTrue(any(r.get('handoffUs', {}).get('admitToReply') == 644075
                            for r in handoff['longReadIntervals']))
        i = max(i for i, line in enumerate(trace) if line.startswith('PCM_ACK 73728 '))
        broken = interruption(events, trace[:i]+trace[i+1:])
        self.assertNotIn('markedHandoff', broken)
        self.assertIn('acknowledgement', broken['handoffError'])
        self.assertTrue(broken['playbackFailed'])
        self.assertEqual(broken['error'], 'test')

    def test_missing_playing_must_not_extend_to_next_segment(self):
        events, lines = read_trace(self.root/'200')
        pos = next(e for e in events if e['phase'] == 'gap')['positionUs']
        lines = [line for line in lines if not line.startswith(f'PCM_TIMING playing {pos} ')]
        with self.assertRaisesRegex(ValueError, 'Missing recovery'):
            diagnose(events, lines)

    def test_refuses_unconfirmed_output_reset_or_missing_send(self):
        events, lines = read_trace(self.root/'0')
        reset = next(e for e in events if e['phase'] == 'clockReset')
        reset['completed'] -= 1
        with self.assertRaisesRegex(ValueError, 'Inconsistent output reset'):
            diagnose(events, lines)
        reset['completed'] += 1
        pos = next(e['positionUs'] for e in events if e['phase'] == 'gap')
        i = next(i for i, line in enumerate(lines) if line.startswith(f'PCM_SEND buffering {pos} '))
        lines[i] = lines[i].replace('buffering', 'playing')
        with self.assertRaisesRegex(ValueError, 'Missing matching send'):
            diagnose(events, lines)

    def test_unmarked_tail_cannot_supply_missing_block(self):
        events, lines = read_trace(self.root/'650')
        next(e for e in events if e['phase'] == 'interrupted')['marks'] -= 1
        with self.assertRaisesRegex(ValueError, 'Incomplete trace'):
            diagnose(events, lines)
