"""Compare same-file converter intervals before examining playback reports."""
from collections import defaultdict
from itertools import product
import json
from pathlib import Path
import sys

from converter_clock import bounds, gap_phases, load_events, markers
from converter_drift import MODES, TOL
from converter_quiet import LIMIT


def intersections(files, tolerance):
    # 每个三元组只在最晚的起始处生成一次。同一进程预取后继不能截断前段区间。
    active = {m: {} for m in MODES}
    for start, mode, segment, end in sorted(files):
        left = start + tolerance
        right = end - tolerance
        if right <= left:
            continue
        for group in active.values():
            for key in list(group):
                if group[key] <= left:
                    del group[key]
        active[mode][segment] = right
        for triple in product(*([segment] if m == mode else active[m] for m in MODES)):
            yield left, min(active[m][s] for m, s in zip(MODES, triple)), triple


def run(root, pattern, traces, reference, tolerance):
    files = []
    gaps = defaultdict(list)
    checked = 0
    for mode in MODES:
        folder = root / pattern.format(mode)
        rows = list(map(json.loads, (folder/'playback.jsonl').read_text().splitlines()))
        head = rows[0]
        if head['stallMs'] != mode or [r['maxBufferedUs'] for r in rows
                                       if r['phase'] == 'drained'] != [LIMIT]:
            raise ValueError('Unexpected mode or capacity')
        events = traces.pop(head['pid'])
        starts, notices = markers(events, head['batches'])
        files.extend((at, mode, key, notices[key]) for key, at in starts.items())
        native = json.loads((folder/'timing.json').read_text())['details'] if reference else None
        low, high = bounds(rows, events, tolerance)
        phases = gap_phases(rows, events, tolerance, native)
        deliveries = [row for row in rows if row['phase'] == 'gap']
        for i, phase in enumerate(phases):
            t = phase['gapUs']
            item = dict(codec=phase['codec'], playedUs=phase['playedUs'], marked=phase['marked'],
                        successorRequested=phase['successorRequested'],
                        deliveryUs=[low+t, high+t])
            if reference:
                item['emptyUs'] = native[i]['epochUs']
                item['observedUs'] = deliveries[i]['epochUs']
                checked += 1
            gaps[mode, phase['segment']].append(item)

    # 独立统计文件交叠、同文件报告、报告送达和已知原生耗尽，不从下一段借时间。
    checked_inside = set()
    empty_before = set()
    count = matched = delivered = emptied = 0
    selected = []
    for a, b, triple in intersections(files, tolerance):
        count += 1
        members = [gaps.get((m, s), []) for m, s in zip(MODES, triple)]
        same = all(members)
        inside = all(any(a <= g['deliveryUs'][0] and g['deliveryUs'][1] <= b for g in group)
                     for group in members)
        matched += same
        delivered += inside
        if reference:
            for mode, group in zip(MODES, members):
                for g in group:
                    if a <= g['deliveryUs'][0] and g['deliveryUs'][1] <= b:
                        if not a <= g['observedUs'] <= b:
                            raise ValueError('Delivery outside predicted intersection')
                        key = (mode, g['observedUs'])
                        checked_inside.add(key)
                        if g['emptyUs'] < a-2*tolerance:
                            empty_before.add(key)
            emptied += all(any(a <= g['emptyUs'] <= b for g in group) for group in members)
        if same or b-a > LIMIT or (reference and any(
                a <= g['deliveryUs'][0] and g['deliveryUs'][1] <= b
                for group in members for g in group)):
            selected.append(dict(startUs=a, endUs=b, lowerUs=b-a, segments=triple,
                                 startup=any(s <= 2 for s in triple), reports=members,
                                 allDeliveredInside=inside))
    return dict(referenceReports=checked, verifiedInside=len(checked_inside),
                emptyBeforeAtLeastOneMatch=len(empty_before),
                combinations=count, allReported=matched, allDeliveredInside=delivered,
                allEmptyInside=emptied if reference else None, selected=selected)


def analyze(root, tolerance=TOL):
    history = load_events(root/'events-us.txt.gz')
    reference = load_events(root/'reference-us.txt.gz')
    result = dict(historical=run(root, '../../2026-12-20/mac-mix-{}', history, False, tolerance),
                  timing=run(root, '../timing-1440-{}', reference, True, tolerance),
                  wake=run(root, '../scheduler-wake-3360/{}', reference, True, tolerance))
    if history or reference:
        raise ValueError('Unused converter log')
    return result


if __name__ == '__main__':
    print(json.dumps({t: analyze(Path(sys.argv[1]), t) for t in (1000, TOL)}, indent=2))
