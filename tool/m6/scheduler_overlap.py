"""Align macOS playback timers across the three simultaneous diagnostic processes."""
from bisect import bisect_left, bisect_right
import json
from pathlib import Path
import sys

from sequence_timing import observed_stalls, read_trace


def common_intervals(traces, minimum=100000):
    # 半开区间逐组求交。相邻两次定时器回调之间有一次实际执行，不能拼接。
    shared = None
    for spans in traces:
        if any(end <= start for start, end in spans) or any(
                a[1] > b[0] for a, b in zip(spans, spans[1:])):
            raise ValueError('Overlapping or unordered timer spans')
        if shared is None:
            shared = list(spans)
            continue
        matches = []
        index = 0
        for start, end in shared:
            while index < len(spans) and spans[index][1] <= start:
                index += 1
            for i in range(index, len(spans)):
                a, b = spans[i]
                if a >= end:
                    break
                left, right = max(a, start), min(b, end)
                if right-left >= minimum:
                    matches.append((left, right))
        shared = matches
    return shared or []


def activity_points(events, lines):
    # 同一次接收可能出现在多个状态快照中。只统计不同墙钟时间，不据此计算吞吐。
    points = {name: set() for name in ('decoder', 'main', 'pcm', 'dart')}
    for line in lines:
        if line.startswith('PCM_BLOCK '):
            ready, main, read = map(int, line.split()[4:])
            points['decoder'].add(ready)
            points['main'].update((main, read))
        elif line.startswith('PCM_SEND '):
            points['main'].update(map(int, line.split()[3:]))
        elif line.startswith('PCM_TIMING '):
            observed, main, admitted, replied = map(int, line.split()[3:])
            points['pcm'].update((observed, admitted))
            points['main'].update((main, replied))
    fields = {'input': ('requestUs', 'allocationUs', 'submitUs'),
              'delivery': ('receivedUs', 'returnedUs', 'listenUs')}
    for event in events:
        points['dart'].update(event[k] for k in fields.get(event['phase'], ()))
    return {name: sorted(times - {0}) for name, times in points.items()}


def inside(points, start, end):
    # 定时器回调本身就是执行证据，因此排除两个端点。
    return {name: ts[bisect_right(ts, start):bisect_left(ts, end)]
            for name, ts in points.items()}


def compare(root, *, activity=False):
    channels = {}

    spans, modes = [], {}
    for mode in (0, 200, 650):
        events, lines = read_trace(root/str(mode))
        if activity:
            channels[mode] = activity_points(events, lines)
        header = events[0]
        if header['stallMs'] != mode or header['mode'] != 'decoded':
            raise ValueError('Wrong process')
        for name in ('main', 'pcm'):
            spans.append([tuple(map(int, line.split()[2:])) for line in lines
                          if line.startswith(f'PCM_DELAY {name} ')])
        # 只对比各进程共同出现的 Dart 记录。中断时可能缺少原生事件或回执。
        modes[mode] = (header['pid'], observed_stalls(events) or [],
                       [e['epochUs'] for e in events if e['phase'] == 'gap'])
    if len({pid for pid, _, _ in modes.values()}) != 3:
        raise ValueError('Expected three distinct processes')
    rows = []
    for start, end in common_intervals(spans):
        stalls = [mode for mode, (_, windows, _) in modes.items()
                  if any(w['startUs'] < end and start < w['endUs'] for w in windows)]
        next_gaps = {mode: next((t-end for t in times if t >= end), None)
                     for mode, (_, _, times) in modes.items()}
        rows.append(dict(startUs=start, endUs=end, durationUs=end-start,
                         stallModes=stalls, nextDartGapAfterUs=next_gaps))
        if activity:
            rows[-1]['activityUs'] = {mode: inside(points, start, end)
                                      for mode, points in channels.items()}
    return sorted(rows, key=lambda row: -row['durationUs'])


if __name__ == '__main__':
    print(json.dumps(compare(Path(sys.argv[1]), activity="--activity" in sys.argv[2:]), indent=2))
