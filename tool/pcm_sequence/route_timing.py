"""汇总段末复核、主线程交付、补写三个连续区间。保留波形失败时的延迟。"""
from collections import Counter
from math import ceil
from pathlib import Path
from statistics import median
import sys


def summary(values):
    ordered = sorted(values)
    return '/'.join(f'{x / 1000:.1f}' for x in
                    (median(ordered), ordered[ceil(len(ordered) * .95) - 1], ordered[-1]))


def read(path):
    lines = path.read_text().splitlines()
    header = 'boundary,checkNs,mainNs,submitNs'
    timed = header + ',startNs'
    detailed = timed + ',deviceNs,rateNs,sizeNs,layoutNs'
    if not lines or lines[0] not in (header, timed, detailed):
        raise ValueError(f'{path}: missing timing header')
    width = len(lines[0].split(','))
    rows = []
    for line in lines[1:]:
        if line.startswith('checks='):
            break
        row = list(map(int, line.split(',')))
        if len(row) != width or row[0] != len(rows) + 1 or min(row[1:]) < 0:
            raise ValueError(f'{path}: malformed interval {line}')
        if width == 9 and (min(row[5:]) == 0 or sum(row[5:]) > row[1]):
            raise ValueError(f'{path}: inconsistent property durations')
        if width >= 5 and rows and row[4] < rows[-1][4] + rows[-1][1]:
            raise ValueError(f'{path}: overlapping serial checks')
        rows.append(row)
    count = len(rows) + 2
    if count not in (300, 9600):
        raise ValueError(f'{path}: incomplete timing ({len(rows)} rows)')
    tail = lines[len(rows) + 1:]
    passed = (len(tail) == 2 and tail[0] == f'checks={count} empty=0' and
              tail[1].startswith(f'PASS player node: {count * 576} exact samples,'))
    return rows, passed


def slow_checks(rows):
    # 阈值仅用于定位，不参与波形与欠载判定。未落在调用内的时间单列。
    counts = Counter()
    for row in rows:
        if row[1] <= 2_000_000:
            continue
        parts = dict(zip(('device', 'rate', 'size', 'layout'), row[5:]))
        parts['other'] = row[1] - sum(row[5:])
        longest = max(parts.values())
        labels = [label for label, value in parts.items() if value == longest]
        counts[labels[0] if len(labels) == 1 else 'tie'] += 1
    return counts


def report(paths):
    ok = True
    print('file status checkUs mainUs submitUs totalUs slowestBoundary startNs')
    for path in paths:
        rows, passed = read(path)
        ok &= passed
        totals = [sum(r[1:4]) for r in rows]
        peak = rows[totals.index(max(totals))]
        print(path.name, 'PASS' if passed else 'FAIL',
              *(summary([r[i] for r in rows]) for i in (1, 2, 3)),
              summary(totals), peak[0], peak[4] if len(peak) >= 5 else '-')
        if len(peak) == 9:
            for i, name in enumerate(('device', 'rate', 'size', 'layout'), 5):
                print(' ', name + 'Us', summary([r[i] for r in rows]), 'atPeakNs', peak[i])
            print('  otherUs', summary([r[1] - sum(r[5:]) for r in rows]))
            print('  checksAbove2msByLongestPart', dict(slow_checks(rows)))
    return ok


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit('usage: route_timing.py LOG ...')
    sys.exit(0 if report(map(Path, sys.argv[1:])) else 1)
