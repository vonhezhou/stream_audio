"""Regression for 512-frame callback timing versus observed content."""
from collections import Counter
from pathlib import Path
import unittest

from audio_init import trials
from render_phase import callback_phase, compare


ROOT = Path(__file__).parent / 'results'


class PhaseTest(unittest.TestCase):
    def test_overload_listener_rejects_failed_registration_and_truncated_reports(self):
        from sequence_timing import overload_events

        begin = 'PCM_OVERLOAD_START 0'
        end = 'PCM_OVERLOAD_END 0'
        self.assertIsNone(overload_events([]))
        self.assertEqual(overload_events([begin, end + ' 0']), [])
        self.assertEqual(overload_events([begin, end + ' 2 51 51']), [51, 51])
        for rows in ([begin], [begin + '1', end + ' 0'], [begin, begin, end + ' 0'],
                     [begin, end + ' 2 52 51'], [begin, end + ' 2 51'],
                     [begin, 'PCM_OVERLOAD_END -1 0'], [begin, end + ' 129' + ' 51'*129]):
            with self.assertRaises(ValueError):
                overload_events(rows)

    def test_boundary_frame_belongs_to_previous_quantum(self):
        lines = ['PCM_RENDER 0 512 10 10000 10000 10000',
                 'PCM_RENDER 512 1 20 20667 20667 20667',
                 'PCM_RENDER 513 511 30 20668 20668 20668']
        phase = callback_phase(lines)
        self.assertLess(max(abs(delta) for _, delta in phase), 2)

    def test_lost_audio_can_have_no_late_callback(self):
        totals = Counter()
        invisible = {}
        untagged = set()
        for trial in trials():
            for path in sorted(trial.rglob('playback.jsonl*')):
                if path.parent == ROOT / '2026-12-21/long-node/1/paired-320':
                    with self.assertRaisesRegex(ValueError, 'supply gaps'):
                        compare(path.parent)
                    continue
                row = compare(path.parent)
                missing = row['missing']
                if missing is None:
                    if row['late']:
                        untagged.add(row['pid'])
                elif missing and not row['late']:
                    loss, = missing
                    invisible[row['pid']] = loss['frames'], loss['callbackEnds']
                totals[None if missing is None else bool(missing), bool(row['late'])] += 1
        self.assertEqual(invisible, {26148: (1024, 0), 26150: (1024, 0)})
        self.assertEqual(untagged, {95565, 95566})
        self.assertEqual(totals, {(False, False): 69, (True, True): 21,
                                  (True, False): 2, (None, True): 2, (None, False): 10})

    def test_brief_stalls_are_observed_independently_of_callback_delay(self):
        import json
        from run_fixed_stalls import brief_pause_span
        from sequence_timing import read_trace

        root = ROOT / '2026-12-22/brief-pause'
        status = dict(line.split() for line in (root/'status').read_text().splitlines())
        self.assertEqual(len(status), 8)
        self.assertEqual(status['control'], '0')
        self.assertEqual(compare(root/'control')['missing'], [])
        for trial, code in status.items():
            if trial == 'control':
                continue
            with self.subTest(trial=trial):
                folder = root / trial
                events, lines = read_trace(folder)
                pause = json.loads((folder/'pause.json').read_text())
                self.assertEqual(pause['pid'], events[0]['pid'])
                brief_pause_span(folder, pause['pid'], lines, pause['beginUs'], pause['endUs'])
                result = compare(folder)
                self.assertEqual(code, '1')
                loss, = result['missing']
                self.assertEqual(loss['frames'], 1024)
                if trial.startswith('adjusted'):
                    self.assertEqual(loss['first'], pause['targetFrame'])
                    self.assertFalse(loss['callbackEnds'])
                    self.assertFalse(result['late'])
                if trial.startswith('brief'):
                    self.assertEqual(loss['lateEnds'], 1)
        hidden = compare(root/'frame280064')
        self.assertEqual(hidden['late'], [])
        self.assertEqual(hidden['missing'], [
            dict(first=280576, frames=1024, callbackEnds=0, lateEnds=0)])
        # 无注入基线同样有自然的等待区间，不能直接认定信号覆盖成功。
        events, lines = read_trace(root/'control')
        start, = [int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')]
        with self.assertRaisesRegex(ValueError, 'counter coverage'):
            brief_pause_span(root/'control', events[0]['pid'], lines, start, start + 18000)
        with self.assertRaisesRegex(ValueError, 'during playback'):
            brief_pause_span(root/'control', events[0]['pid'], lines, start-20000, start)

    def test_device_notifications_against_independent_node_gaps(self):
        import json
        from sequence_timing import correlate, read_trace

        root = ROOT / '2026-12-22/overload'
        system = {r['pid']: r for r in json.loads((root/'pair.json').read_text())}
        coverage = {}
        for record in json.loads((root/'report.json').read_text()):
            trial = record['trial']
            events, lines = read_trace(root / trial)
            report = correlate(events, lines)
            node = report['node']
            coverage[trial] = node['contentSpanUs']
            marks = report['overloadHostUs']
            self.assertEqual(marks, record['overloadHostUs'])
            self.assertEqual(report['gaps'], 0)
            if node['continuous']:
                self.assertEqual(marks, [])
                continue
            losses = node['replacements']
            self.assertEqual(len(marks), 2 * len(losses))
            for loss in losses:
                start, end = loss['hostSpanUs']
                self.assertEqual(sum(start <= t < end for t in marks), 2)
            if trial == 'inside/brief-0':
                self.assertFalse(compare(root / trial)['late'])
            if trial == 'paused/pause-0':
                pid = events[0]['pid']
                first, second = losses
                pause = json.loads((root/trial/'pause.json').read_text())
                frames = [row['frame'] for row in system[pid]['io']]
                self.assertEqual(frames, [f for loss in losses for f in
                                          (loss['sample'] + 512, loss['sample'] + loss['frames'])])
                self.assertLess(system[pid]['io'][1]['recordUs'], pause['beginUs'])
                self.assertLess(pause['beginUs'], system[pid]['io'][2]['recordUs'])
                self.assertEqual((first['frames'], second['frames']), (1536, 3072))
        self.assertEqual(len(coverage), 13)
        for group, count in [(('reference/', 'paused/'), 2), (('peer/', 'targeted/'), 2),
                             (('six-a/', 'six-b/'), 6)]:
            spans = [span for name, span in coverage.items() if name.startswith(group)]
            self.assertEqual(len(spans), count)
            self.assertGreater(min(b for _, b in spans) - max(a for a, _ in spans), 12600000)
