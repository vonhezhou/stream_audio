import json
from pathlib import Path
import tempfile
import unittest

from run_fixed_stalls import attach_activity
from process_activity import activity, compare_peers, plateaus, progress_inside
from sequence_timing import correlate, read_trace


class ActivityTest(unittest.TestCase):
    def test_clip_to_content_exclude_read_time_and_observer_stall(self):
        rows = [f'42 {t} {t+100} 30 20' for t in range(0, 80001, 2000)
                if not 30000 < t < 46000]
        result = plateaus(rows, 42, 1000, 77800)
        self.assertEqual(result['unchanged'], [[1000, 30000], [46100, 77800]])
        self.assertEqual(result['maxIntervalUs'], 16000)
        self.assertEqual(result['longest']['userUnchanged'], [46100, 77800])

    def test_either_counter_advancing_breaks_plateau(self):
        rows = [f'42 {t} {t} {int(t>=18000)} {int(t>=34000)}' for t in range(0, 50001, 1000)]
        report = plateaus(rows, 42, 1, 50000)
        self.assertEqual(report['unchanged'], [])
        self.assertEqual(report['userUnchanged'], [[18000, 50000]])
        for invalid in (rows[1:], rows[:-1], rows[::-1], rows + ['43 51000 51000 1 1'],
                        rows + ['42 51000 51000 0 2']):
            with self.assertRaises(ValueError):
                plateaus(invalid, 42, 1, 50000)

    def test_progress_excludes_reads_straddling_peer_window_and_rejects_holes(self):
        rows = [(42, t, t+100, 5 if t < 6000 else 10, 0) for t in range(0, 12001, 2000)]
        self.assertEqual(progress_inside(rows, 10, 12050)['advances'], 1)
        self.assertEqual(progress_inside(rows, 4100, 12050)['advances'], 0)
        with self.assertRaisesRegex(ValueError, 'coverage'):
            progress_inside(rows[:2] + rows[-2:], 0, 12100)
        with self.assertRaisesRegex(ValueError, 'Insufficient'):
            progress_inside(rows, 10, 3000)


class PlaybackActivityTest(unittest.TestCase):
    root = Path(__file__).parent / 'results/2026-12-22/process-activity'

    def replay(self, folder):
        events, lines = read_trace(folder)
        report = correlate(events, lines)
        pid = events[0]['pid']
        self.assertEqual((folder/'exit-code').read_text().strip(), '0')
        self.assertEqual(report['gaps'], 0)
        return pid, report, activity(folder, pid, lines, report['fineDelays'])

    def test_first_sampler_missed_start_and_positive_control_stalls(self):
        with self.assertRaisesRegex(ValueError, 'Missing playback start'):
            self.replay(self.root/'late-start/process-pause/pause-0')
        folder = self.root/'ready/process-pause/pause-0'
        pid, report, sample = self.replay(folder)
        pause = json.loads((folder/'pause.json').read_text())
        self.assertEqual(pause['pid'], pid)
        begin, end = sample['userUnchanged'][0]
        self.assertLessEqual(abs(begin - pause['beginUs']), 2000)
        self.assertLessEqual(abs(end - pause['endUs']), 2000)
        self.assertEqual(end - begin, 54075)
        self.assertEqual(sample['overlapUs'], [dict(main=34917, pcm=34917)])
        self.assertEqual(report['node']['replacements'][0]['frames'], 2560)
        self.assertFalse(report['node']['continuous'])

    def test_compare_whole_playback_maximum_with_independent_system_clock(self):
        clean, missing, spans = [], {}, []
        system = json.loads((self.root/'six/system.json').read_text())
        for group in ('ready', 'six'):
            for folder in (self.root/group).glob('*/control-*-0'):
                pid, report, sample = self.replay(folder)
                node = report['node']
                if group == 'six':
                    spans.append(node['contentSpanUs'])
                a, b = sample['longest']['userUnchanged']
                if node['continuous']:
                    clean.append(b-a)
                    continue
                loss, = node['replacements']
                records = [row for row in system if row['pid'] == pid]
                event, = [row for row in records if row.get('cmio') and row.get('voiceIO')]
                frames = sorted(row['frame'] for row in records if 'frame' in row)
                self.assertEqual(frames[-1], loss['sample'] + loss['frames'])
                self.assertLessEqual(abs(a - event['reportUs']), 2000)
                self.assertGreater(report['lossHandoff'][0]['minLeadUs'], 350000)
                missing[pid] = (loss['frames'], b-a)
                if pid == 26150:
                    self.assertEqual(report['fineDelays'], dict(main=[], pcm=[]))
        self.assertEqual(len(spans), 6)
        self.assertGreater(min(b for _, b in spans) - max(a for a, _ in spans), 12650000)
        self.assertEqual((len(clean), min(clean), max(clean)), (10, 9217, 10324))
        self.assertEqual(missing, {26145: (1024, 23836), 26146: (512, 18646),
                                   26148: (1024, 18798), 26149: (1024, 14161),
                                   26150: (1024, 16334)})


    def test_six_process_losses_and_cpu_windows_are_sequential(self):
        result = compare_peers(sorted((self.root/'six').glob('*/control-*-0')))
        losses, windows = result['losses'], result['windows']
        order = [26145, 26149, 26150, 26148, 26146]
        for records, clock in [(losses, 'hostSpanUs'), (windows, 'epochSpanUs')]:
            self.assertEqual([r['pid'] for r in records], order)
            for left, right in zip(records, records[1:]):
                self.assertLessEqual(left[clock][1], right[clock][0])
        self.assertEqual(losses[1]['hostSpanUs'][1], losses[2]['hostSpanUs'][0])
        for row in windows:
            self.assertEqual(len(row['progress']), 6)
            for pid, counter in row['progress'].items():
                if pid == row['pid']:
                    self.assertEqual(counter['advances'], 0)
                else:
                    self.assertGreaterEqual(counter['advances'], 3)
                    self.assertLessEqual(counter['maxIntervalUs'], 1624)


    def test_post_drain_counter_regression_keeps_node_report_and_failure(self):
        directory = self.root/'wait-first/wait/control-3-0'
        events, lines = read_trace(directory)
        report = correlate(events, lines)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            (path/'activity.log.gz').symlink_to((directory/'full-activity.log.gz').resolve())
            attach_activity(path, events[0]['pid'], lines, report)
        self.assertEqual(report['activityError'], 'Activity clock or counter regression')
        self.assertNotIn('activity', report)
        self.assertTrue(report['node']['continuous'])
        self.assertEqual(report['node']['frames'], 608256)
        self.assertIn('wait 1', (self.root/'wait-first/status').read_text())

    def test_six_simultaneous_outputs_with_and_without_format_query(self):
        main_delays = 0
        for trial in ['wait-first', 'format-first']:
            root = self.root/trial
            logs = sorted(root.glob('*/control-*-0'))
            self.assertEqual(len(logs), 6)
            result = compare_peers(logs)
            self.assertFalse(result['losses'])
            begin, end = result['sharedHostSpanUs']
            self.assertGreater(end-begin, 12600000)
            system = json.loads((root/'system.json').read_text())
            for directory in logs:
                events, lines = read_trace(directory)
                start = events[0]
                self.assertEqual(start['preparation'], directory.parent.name)
                self.assertGreaterEqual(start['elapsedUs'], 10000000)
                self.assertEqual(start.get('outputRate'), 48000 if start['preparation'] == 'format' else None)
                first, = [int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')]
                for row in system:
                    if row['pid'] == start['pid']:
                        self.assertLess(row['recordUs'], first)
                main_delays += sum(l.startswith('PCM_DELAY main ') for l in lines)
                self.assertFalse(any(l.startswith('PCM_DELAY pcm ') for l in lines))
        self.assertEqual(main_delays, 11)
