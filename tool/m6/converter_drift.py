"""Compare same-codec converter progress across concurrent 384 ms sequences."""
from bisect import bisect_left, bisect_right
import json
from pathlib import Path
import sys

from converter_clock import bounds, load_events, markers

CYCLE = 3 * 384000
TOL = 10000
MODES = (0, 200, 650)


def clusters(times):
    # 同一进程的原点误差相消。相隔五秒内的报告共用前后锚点。
    groups = []
    for t in times:
        if not groups or t-groups[-1][-1] > 5000000:
            groups.append([])
        groups[-1].append(t)
    return groups


def window(series, left, right, guard=CYCLE):
    # 两端各避开一轮转换。只比较同类事件，不跨编码比较不同的预取提前量。
    deltas = {}
    edges = []
    for name, times in series.items():
        a = bisect_right(times, left-guard-TOL)-1
        b = bisect_left(times, right+guard+TOL)
        if a < 1 or b >= len(times):
            return None
        deltas[name] = times[b]-times[a]-(b-a)*CYCLE
        edges.extend([times[a], times[b]])
    return dict(firstUs=min(edges), lastUs=max(edges), driftUs=deltas,
                floorUs=min(deltas.values())-2*TOL, ceilingUs=max(deltas.values())+2*TOL)


def compare(series, left, right, guard=CYCLE):
    runs = {ms: window(data, left, right, guard) for ms, data in series.items()}
    if any(run is None for run in runs.values()):
        return None
    return dict(firstUs=min(r['firstUs'] for r in runs.values())-TOL,
                lastUs=max(r['lastUs'] for r in runs.values())+TOL, runs=runs,
                allFloorUs=min(r['floorUs'] for r in runs.values()))


def summarize(rows):
    return dict(count=len(rows), positive=sum(r['allFloorUs'] > 0 for r in rows),
                over100ms=sum(r['allFloorUs'] > 100000 for r in rows),
                maximumFloorUs=max((r['allFloorUs'] for r in rows), default=None))


def analyze_run(root, pattern, events, target, guard):
    series, times, exclusions, planned = {}, {}, [], []
    for ms in MODES:
        path = root/pattern.format(ms)/'playback.jsonl'
        records = list(map(json.loads, path.read_text().splitlines()))
        head = records[0]
        if head['stallMs'] != ms or head['segmentUs'] != 384000:
            raise ValueError('Unexpected segment or stall')
        trace = events.pop(head['pid'])
        lo, hi = bounds(records, trace, TOL)
        starts, notices = markers(trace, head['batches'])
        series[ms] = {codec+label: [t for i, t in sorted(mapping.items()) if i % 3 == phase]
                      for phase, codec in [(1, 'mp3'), (2, 'aac')]
                      for label, mapping in [('Start', starts), ('Notice', notices)]}
        gaps = [e['elapsedUs'] for e in records if e['phase'] == 'gap']
        times[ms] = (lo, hi, gaps)
        exclusions.extend((t+lo, t+hi) for t in gaps)
        planned.extend((e['elapsedUs']+lo, e['elapsedUs']+hi+ms*1000)
                          for e in records if e['phase'] == 'stall')
    exclusions.extend(planned)
    low, high, gaps = times[target]
    reports = []
    missed = []
    for group in clusters(gaps):
        left, right = group[0]+low, group[-1]+high
        row = compare(series, left, right, guard)
        if row is None:
            missed.append(group)
            continue
        row['gapUs'] = group
        row['plannedOverlap'] = any(a <= row['lastUs'] and b >= row['firstUs'] for a, b in planned)
        row['nearbyReports'] = {ms: sum(left-200000 <= t+a and t+b <= right+200000
                                        for t in ts) for ms, (a, b, ts) in times.items()}
        reports.append(row)
    # 同一批记录独立取样，每六轮一个锚点。实际窗口不得重叠或包含报告和计划停顿。
    controls = []
    end = None
    for t in series[0]['mp3Start'][::6]:
        row = compare(series, t-TOL, t+TOL, guard)
        if row is None or (end is not None and row['firstUs'] <= end):
            continue
        if any(a <= row['lastUs'] and b >= row['firstUs'] for a, b in exclusions):
            continue
        controls.append(row)
        end = row['lastUs']
    return dict(targetMs=target, guardUs=guard, reports=reports, unbounded=missed,
                summary=summarize(reports), controls=summarize(controls),
                earlyControls=summarize([r for r in controls if gaps and r['lastUs'] < low+gaps[-1]]),
                withStall=summarize([r for r in reports if r['plannedOverlap']]),
                outsideStall=summarize([r for r in reports if not r['plannedOverlap']]),
                targetPositive=sum(r['runs'][target]['floorUs'] > 0 for r in reports))


def analyze(root, guard=CYCLE):
    old = load_events(root/'events-us.txt.gz')
    reference = load_events(root/'reference-us.txt.gz')
    result = dict(historical=analyze_run(root, '../../2026-12-20/mac-mix-{}', old, 0, guard),
                  timing=analyze_run(root, '../timing-1440-{}', reference, 650, guard),
                  wake=analyze_run(root, '../scheduler-wake-3360/{}', reference, 650, guard))
    if old or reference:
        raise ValueError('Unused converter log')
    return result


if __name__ == '__main__':
    root = Path(sys.argv[1])
    result = analyze(root)
    wider = analyze(root, 2*CYCLE)
    for name, report in result.items():
        report['twoCycleCheck'] = {key: wider[name][key] for key in
                                   ('summary', 'unbounded', 'controls', 'withStall', 'outsideStall')}
    print(json.dumps(result, indent=2))
