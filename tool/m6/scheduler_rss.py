"""Bracket shared timer delays and native starvation with periodic RSS samples."""
from bisect import bisect_right
import json
from pathlib import Path
import sys

from scheduler_gaps import diagnose
from scheduler_overlap import compare
from sequence_timing import read_trace


def timeline(events, shared, outside):
    # 仅用周期采样，欠载、注入和退出时额外记录的 RSS 会造成事件选择偏差。
    samples = [e for e in events if e['phase'] == 'playing']
    times = [e['epochUs'] for e in samples]
    if (len(samples) < 2 or any(e['pid'] != events[0]['pid'] or e['rssBytes'] <= 0
                               for e in samples)
            or any(b <= a for a, b in zip(times, times[1:]))):
        raise ValueError('Invalid periodic RSS samples')

    def point(i):
        if i < 0 or i >= len(samples):
            return None
        return {key: samples[i][key] for key in ('epochUs', 'elapsedUs', 'rssBytes')}

    def bracket(points):
        if not points:
            return None
        first = min(points)
        i = bisect_right(times, first)
        return dict(epochUs=first, before=point(i-1), after=point(i))

    # 以事件开始时间归属半开区间，不将末次采样后的中断补成完整采样周期。
    largest = max(range(1, len(samples)),
                  key=lambda i: samples[i-1]['rssBytes']-samples[i]['rssBytes'])
    delta = samples[largest-1]['rssBytes'] - samples[largest]['rssBytes']
    drop = None
    if delta > 0:
        def count(points):
            return sum(times[largest-1] <= t < times[largest] for t in points)
        drop = dict(before=point(largest-1), after=point(largest), bytes=delta,
                    sharedStarts=count(shared), outsideStarts=count(outside))
    return dict(samples=len(samples), largestDrop=drop, firstShared=bracket(shared),
                firstOutside=bracket(outside), outside=len(outside))


def report(root):
    shared = [row['startUs'] for row in compare(root) if not row['stallModes']]
    runs = {}
    for mode in (0, 200, 650):
        events, lines = read_trace(root/str(mode))
        data = diagnose(events, lines)
        times = [g['epochUs'] for g in data['gaps'] if not g['inStall']]
        runs[mode] = dict(terminal=data['terminal'], **timeline(events, shared, times))
    return dict(sharedOutside=len(shared), runs=runs)


if __name__ == '__main__':
    print(json.dumps(report(Path(sys.argv[1])), indent=2))
