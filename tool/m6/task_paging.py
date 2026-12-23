"""Align external macOS paging counters with each verified playback timer interval."""
import csv
import gzip
import json
from pathlib import Path
import sys

from scheduler_gaps import diagnose
from sequence_timing import read_trace


TASK = ('faults', 'pageins', 'cowFaults', 'contextSwitches')
HOST = ('Swapins', 'Swapouts', 'Compressions', 'Decompressions', 'Pageins', 'Pageouts')


def validate(rows, keys):
    if len(rows) < 2:
        raise ValueError('Not enough paging observations')
    previous = None
    for row in rows:
        if not 0 < row['startUs'] <= row['endUs'] or any(row[k] < 0 for k in keys):
            raise ValueError('Invalid paging observation')
        if previous and (previous['endUs'] > row['startUs']
                         or any(previous[k] > row[k] for k in keys)):
            raise ValueError('Regressing paging clock or counters')
        previous = row


def delta(a, b, keys):
    return dict(startUs=a['startUs'], endUs=b['endUs'],
                counts={k: b[k] - a[k] for k in keys})


def bracket(rows, keys, start, end):
    # 计数读取也有耗时。前一次读取须已结束，后一次读取须尚未开始。
    before = next((r for r in reversed(rows) if r['endUs'] <= start), None)
    after = next((r for r in rows if r['startUs'] >= end), None)
    if before is None or after is None:
        return None
    return delta(before, after, keys)


def stream(path):
    if path.exists():
        return path.open()
    return gzip.open(str(path)+'.gz', 'rt')


def report(root):
    with stream(root/'host.jsonl') as source:
        host = list(map(json.loads, source))
    validate(host, HOST)
    if len({row['header'] for row in host}) != 1:
        raise ValueError('Inconsistent vm_stat headers')
    tasks = {}
    with stream(root/'tasks.csv') as source:
        for row in csv.DictReader(source):
            point = {k: int(v) for k, v in row.items()}
            point['startUs'] = point.pop('beginUs')
            tasks.setdefault(point['pid'], []).append(point)
    runs = {}
    for mode in (0, 200, 650):
        events, lines = read_trace(root/'parallel'/str(mode))
        header = events[0]
        pid = header['pid']
        if header['stallMs'] != mode or not header.get('taskPaging') or pid not in tasks:
            raise ValueError('Unmatched paging process')
        rows = tasks.pop(pid)
        validate(rows, TASK)
        data = diagnose(events, lines)
        # 只统计播放期间完整采得的点，排除释放后的 35 秒。
        first = next(e['requestUs'] for e in events if e['phase'] == 'input')
        last = next(e['epochUs'] for e in events if e['phase'] == data['terminal'])
        rows = [r for r in rows if first <= r['startUs'] and r['endUs'] <= last]
        validate(rows, TASK)
        summary = delta(rows[0], rows[-1], TASK)
        summary.update(samples=len(rows), pid=pid, terminal=data['terminal'],
                       unobservedStartUs=rows[0]['startUs']-first,
                       unobservedEndUs=last-rows[-1]['endUs'],
                       maxSpacingUs=max(b['endUs']-a['startUs'] for a,b in zip(rows, rows[1:])))
        for window in data['mainCpu']:
            start, end = window['startUs'], window['endUs']
            window['taskBracket'] = bracket(rows, TASK, start, end)
            window['hostBracket'] = bracket(host, HOST, start, end)
        runs[mode] = dict(summary=summary, delays=data['mainCpu'],
                          outsideGaps=[g['epochUs'] for g in data['gaps'] if not g['inStall']])
    if tasks:
        raise ValueError('Unexpected paging process')
    return dict(host=dict(header=host[0]['header'], samples=len(host), **delta(host[0], host[-1], HOST)),
                runs=runs)


if __name__ == '__main__':
    print(json.dumps(report(Path(sys.argv[1])), indent=2))
