"""Compare API 33 mixer period positions inside the original capture packets."""
import argparse
from bisect import bisect_right
from collections import Counter
import json
from pathlib import Path

from android_edges import inspect
from android_packets import PERIOD, packet_index
from android_plateaus import calibration, recordings
from virtio_template import read


def point(edges, frame):
    if not 0 <= frame < edges[-1]:
        raise ValueError('Position outside capture')
    index = bisect_right(edges, frame)
    start = edges[index-1] if index else 0
    return index, frame-start, edges[index]-start


def half(edges, low, high):
    # 包和半包均为左闭右开。跨包的候选不能只按两端所处的半区判断。
    if low > high:
        raise ValueError('Reversed bounds')
    left, x, n = point(edges, low)
    right, y, _ = point(edges, high)
    if left != right or 2*x < n <= 2*y:
        return 'uncertain'
    return 'first' if 2*x < n else 'second'


def summarize(edges, rows):
    counts = Counter()
    cases = []
    for block, low, high, delta in rows:
        if delta is None or delta < 0:
            raise ValueError('Unresolved interval')
        kind = 'shift' if delta else 'steady'
        counts[kind+'_'+half(edges, low, high)] += 1
        if not delta:
            continue
        # 只改变当前交界，不累计扣除前面已测到的位移。
        for label, offset in [('before', -delta), ('minusOne', -1), ('plusOne', 1)]:
            counts[label+'_'+half(edges, low+offset, high+offset)] += 1
        cases.append(dict(block=block, frames=delta, first=point(edges, low),
                          last=point(edges, high)))
    return dict(counts=dict(sorted(counts.items())), cases=cases)


def direct(root, path, packets):
    report, raw = read(root, path)
    if 'unresolved' in report:
        return dict(unresolved=report['unresolved'])
    edges, _ = packet_index(packets.read_text().splitlines(), len(raw))
    return summarize(edges, direct_rows(report))


def direct_rows(report):
    period = report['period']
    left, right = [c['trace'] for c in report['channels']]
    if left['changes'] != right['changes'] or left['initialOffset'] != right['initialOffset']:
        raise ValueError('Stereo positions disagree')
    changes = {row['block']: row['delta'] for row in left['changes']}
    offset = left['initialOffset']
    rows = []
    for block in range(0, 33600+24000, period):
        delta = changes.get(block, 0)
        offset += delta
        # 和跳变形状对照一样，只统计同一遍信号内两个完整周期的交界。
        if any(start+period <= block <= start+24000-period for start in (4800, 33600)):
            rows.append((block, block+offset, block+offset, delta))
    return rows


def analyze(root):
    values = calibration(root)
    results = {}
    for path, raw, copies in recordings(root, values):
        edges, _ = packet_index((path/'packets.txt').read_text().splitlines(), len(raw))
        for name, groups in copies:
            groups = list(groups)
            shifts = {g['block']: g['nearest'] for g in inspect(raw, values, groups)['gaps']}
            rows = [(i*PERIOD, low, high, shifts.get(i*PERIOD, 0))
                    for i, (low, high) in enumerate(groups) if i]
            results[str(path.relative_to(root))+'/'+name] = summarize(edges, rows)
    files = sorted((root/'android-virtio').glob('p*-n*.json'))
    controls = {name: direct(root, root/'android-virtio'/(name+'.json'),
                             root/'android-period'/(name+'.txt'))
                for name in ('pair-48000', 'parallel')}
    return dict(playbacks=results, audioTrack=controls,
                tinyplay={p.stem: direct(root, p, p.with_suffix('.txt')) for p in files})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
