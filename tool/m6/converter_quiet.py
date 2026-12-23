"""Measure shared gaps in converter logs, never infer silence from missing log lines."""
from bisect import bisect_right
from collections import defaultdict
import json
from pathlib import Path
import sys

from converter_clock import bounds, gap_phases, load_events
from converter_drift import CYCLE, MODES, TOL

LIMIT = 500000


def intervals(traces):
    # 仅保留三个进程均已开始且未退出的时段。任何一路的事件都会截断空窗。
    if set(traces) != set(MODES) or any(not t or t != sorted(t) for t in traces.values()):
        raise ValueError('Missing or unordered timestamps')
    begin = max(t[0] for t in traces.values())
    end = min(t[-1] for t in traces.values())
    merged = sorted({at for trace in traces.values() for at in trace if begin <= at <= end})
    if len(merged) < 2:
        raise ValueError('No common trace interval')
    return list(zip(merged, merged[1:]))


def analyze_run(root, pattern, events, reference):
    stamps, traces, reports, native = {}, {}, {}, {}
    exclude = []
    for mode in MODES:
        folder = root / pattern.format(mode)
        rows = list(map(json.loads, (folder/'playback.jsonl').read_text().splitlines()))
        head = rows[0]
        if (head['stallMs'] != mode or head['segmentUs'] != 384000 or
                [r['maxBufferedUs'] for r in rows if r['phase'] == 'drained'] != [LIMIT]):
            raise ValueError('Unexpected stall, segment or capacity')
        trace = events.pop(head['pid'])
        lo, hi = bounds(rows, trace, TOL)
        traces[mode] = trace
        stamps[mode] = [t for t, _ in trace]
        reports[mode] = [(r['elapsedUs']+lo, r['elapsedUs']+hi)
                         for r in rows if r['phase'] == 'gap']
        exclude.extend(reports[mode])
        exclude.extend((r['elapsedUs']+lo, r['elapsedUs']+hi+mode*1000)
                       for r in rows if r['phase'] == 'stall')
        if reference:
            details = json.loads((folder/'timing.json').read_text())['details']
            gap_phases(rows, trace, TOL, details)
            native[mode] = [d['epochUs'] for d in details]

    def control(x, y):
        return not any(a <= y+CYCLE+TOL and b >= x-CYCLE-TOL for a, b in exclude)

    spans = intervals(stamps)
    # 同一进程、同一对相邻事件作为对照。Ogg 无转换日志，不能把间隔直接归因于线程停顿。
    baseline = defaultdict(list)
    longest = {}
    for mode, trace in traces.items():
        for (x, before), (y, after) in zip(trace, trace[1:]):
            if control(x, y):
                baseline[mode, before, after].append(y-x)
                if mode not in longest or y-x > longest[mode]['spanUs']:
                    longest[mode] = dict(startUs=x, spanUs=y-x, before=before, after=after)
    # 将各路对照中最长的间隔起点人为对齐，是这些对照任意平移后的重叠上界。
    aligned = min(longest[mode]['spanUs'] for mode in MODES)

    long = []
    for x, y in spans:
        if y-x-2*TOL <= LIMIT:
            continue
        processes = {}
        for mode, trace in traces.items():
            i = bisect_right(stamps[mode], x)
            (a, before), (b, after) = trace[i-1:i+1]
            controls = baseline[mode, before, after]
            processes[mode] = dict(before=before, after=after, enclosingUs=b-a,
                                   controlCount=len(controls), controlMaxUs=max(controls, default=None),
                                   nearbyReports=[[lo-y, hi-y] for lo, hi in reports[mode]
                                                  if lo >= x-CYCLE+TOL and hi <= y+CYCLE-TOL])
            if reference:
                processes[mode]['emptyAfterStartUs'] = [
                    t-x for t in native[mode] if x+TOL <= t <= y-TOL]
        long.append(dict(startUs=x, endUs=y, spanUs=y-x, lowerUs=y-x-2*TOL,
                         excessOverAlignedUs=y-x-aligned-4*TOL, runs=processes))
    controls = [y-x for x, y in spans if control(x, y)]
    return dict(intervals=len(spans), controlCount=len(controls), controlMaxUs=max(controls),
                maxUs=max(y-x for x, y in spans), longestControls=longest,
                alignedControlUs=aligned, overCapacity=long)


def analyze(root):
    old = load_events(root/'events-us.txt.gz')
    ref = load_events(root/'reference-us.txt.gz')
    result = dict(historical=analyze_run(root, '../../2026-12-20/mac-mix-{}', old, False),
                  timing=analyze_run(root, '../timing-1440-{}', ref, True),
                  wake=analyze_run(root, '../scheduler-wake-3360/{}', ref, True))
    if old or ref:
        raise ValueError('Unused converter trace')
    return result


if __name__ == '__main__':
    print(json.dumps(analyze(Path(sys.argv[1])), indent=2))
