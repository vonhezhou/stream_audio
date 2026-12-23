import gzip
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from android_mixer import analyze, compare, parse_writes, span, writes


def trace():
    lines = []
    for track in (1, 2):
        def add(t, event):
            lines.append(f' AudioOut_D-465 ( 337) [001] ..... {track}.{t:06}: tracing_mark_write: {event}')

        for i, remaining in enumerate(range(24000, 0, -1056)):
            t = i * 22000
            ready = f'C|337|nRdy{track}|{remaining}'
            if remaining == 768:
                # 短尾可能先经历 sleep，再次报告同样的可用帧数才 write。
                add(t, ready)
                add(t + 1, 'B|337|sleep')
                add(t + 2, 'E|337')
            add(t + 3, ready)
            if track == 2:
                add(t + 4, 'C|337|nRdy1|0')
            add(t + 5, 'B|337|write')
            add(t + 25, 'E|337')
    return f'entries-in-buffer/entries-written: {len(lines)}/{len(lines)}\n' + '\n'.join(lines)


class AndroidMixerTest(unittest.TestCase):
    def test_trailing_sleep_and_stale_empty_track_do_not_move_the_boundary(self):
        first, second = writes(trace())
        self.assertEqual(first[-1], (1484005, 1484025))
        self.assertEqual(second[0], (2000005, 2000025))
        change = dict(previousBlock=1056, block=2112, delta=66)
        channel = dict(trace=dict(periods=23, initialOffset=726, changes=[change]))
        report = dict(period=1056, channels=[channel, channel], playback='split')
        shift, = compare(second, report)['shifts']
        self.assertEqual(shift['endFromFirstStartUs'], 44020)
        self.assertEqual(shift['writeUs'], 20)
        change['previousBlock'] = 0
        with self.assertRaises(ValueError):
            compare(second, report)

    def test_span_counts_unassigned_writes_only_on_the_source_thread(self):
        def report(mode, offset, changes):
            channel = dict(trace=dict(periods=23, initialOffset=offset, changes=changes))
            return dict(period=1056, channels=[channel, channel], playback=mode)

        first = report('split', 100, [dict(block=1056, previousBlock=0, delta=66)])
        second = report('single', 100 + 24*1056 + 66, [])
        raw = trace()
        extra = (' AudioOut_D-465 ( 337) [001] ..... 1.500000: tracing_mark_write: B|337|write\n'
                 ' AudioOut_D-465 ( 337) [001] ..... 1.510000: tracing_mark_write: E|337\n')
        pos = raw.index(' AudioOut_D-465 ( 337) [001] ..... 2.')
        for thread, residual in [('D-465', 0), ('X-500', 1056)]:
            text = raw[:pos] + extra.replace('D-465', thread) + raw[pos:]
            result = span(parse_writes(text), [first, second])
            self.assertEqual(result['residualFrames'], residual)
            self.assertEqual(result['firstShiftFrames'], 66)
        changed = raw[:pos] + raw[pos:].replace('D-465', 'D-466')
        with self.assertRaises(ValueError):
            span(parse_writes(changed), [first, second])

    def test_standby_requires_state_and_separates_both_capture_prefixes(self):
        with TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d/'audio.trace.gz').write_bytes(gzip.compress(trace().encode()))
            (d/'packets.txt').write_text('100 65\n200 25000\n5000000 66\n5000100 26000\n')
            for mode, start in [('single', 65), ('split', 25065 + 67)]:
                channel = dict(trace=dict(periods=23, initialOffset=start, changes=[]))
                report = dict(period=1056, frames=51131, channels=[channel, channel], playback=mode)
                (d/(mode+'.json')).write_text(json.dumps(report))
            with self.assertRaisesRegex(ValueError, 'capture break'):
                analyze(d, check_span=True)
            state = d/'between.txt'
            state.write_text('Output thread mixer\n  Standby: no\n')
            with self.assertRaisesRegex(ValueError, 'not confirmed'):
                analyze(d, standby=True)
            state.write_text('Output thread mixer\n  Standby: yes\n')
            rows = analyze(d, standby=True)['playbacks']
            self.assertEqual([r['signalFrame'] for r in rows], [65, 67])
            self.assertEqual([r['shortFrames'] for r in rows], [65, 66])

    def test_missing_mixer_data_cannot_be_treated_as_continuity(self):
        raw = trace()
        for damaged in [raw.replace('nRdy1|22944', 'nRdy1|21888'),
                        raw.rsplit('\n', 1)[0],
                        raw.replace('entries-written: ', 'entries-written: 9')]:
            with self.assertRaises(ValueError):
                writes(damaged)


if __name__ == '__main__':
    unittest.main()
