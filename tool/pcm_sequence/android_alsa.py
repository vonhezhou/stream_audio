"""Bound the guest ALSA queue between status reads and match source-frame crossings."""
import argparse
import json
from pathlib import Path

from android_modes import summarize
from android_packet_position import direct
from android_packets import PERIOD

CAPACITY = 4*PERIOD
RUNNING, XRUN = 3, 4


def bounds(samples):
    # 只对同一条未重开的流成立。即使相邻两次都满，期间也可能先消费再补写。
    intervals = []
    for a, b in zip(samples, samples[1:]):
        if a[1] > b[0] or a[2] > b[2] or a[3] > b[3]:
            raise ValueError('Clock or pointer reversal')
        intervals.append((a[3], b[3], max(0, a[2]-b[3]), b[1]-a[0]))
    return intervals


def crossing(intervals, frame):
    # 游标恰好等于段末时记入首次到达的区间。跨过多个周期也只用原采样下界。
    for before, after, lower, span in intervals:
        if before < frame <= after:
            return dict(lower=lower, spanUs=span)
    raise ValueError(f'No coverage for frame {frame}')


def bracket(samples, frame):
    # 探针将纳秒向下取整为微秒。后一读数的实际结束时刻可能略晚于记录。
    for a, b in zip(samples, samples[1:]):
        if a[3] < frame <= b[3]:
            return a[0], b[1]+1
    raise ValueError('Incomplete head interval')


def span(samples, start, end):
    a, b = bracket(samples, start), bracket(samples, end)
    return [max(0, b[0]-a[1]), b[1]-a[0]]


def compare(samples, shifts, first):
    start = first*PERIOD
    end = start + 21*PERIOD
    # 两端取回采中新周期的首帧，排除起点已发生的位移，计入终点位移。
    extra = sum(r['frames'] for r in shifts if start < r['block'] <= end)
    ranges = [span(samples, start+d, end+d) for d in (-PERIOD, 0, PERIOD)]
    return dict(firstBlock=start, extraFrames=extra, elapsedUs=ranges[1],
                adjacentUs=[ranges[0], ranges[2]])


def parse(path, starve=False):
    writes, samples = [], []
    for line in path.read_text().splitlines():
        kind, *fields = line.split()
        row = tuple(map(int, fields))
        if row[0] > row[1]:
            raise ValueError('Invalid read or write interval')
        if kind == 'W' and len(row) == 3:
            if row[2] != (len(writes)+1)*CAPACITY or (writes and writes[-1][1] > row[0]):
                raise ValueError('Invalid write')
            writes.append(row)
        elif kind == 'S' and len(row) == 5:
            if row[-1] == 2 and not samples:
                continue
            if row[-1] not in (RUNNING, XRUN) or not 0 <= row[2]-row[3] <= CAPACITY:
                raise ValueError('Bad state or queue depth')
            samples.append(row)
        else:
            raise ValueError('Unexpected record')
    if len(writes) != (8 if starve else 20) or len(samples) < 2:
        raise ValueError('Incomplete run')
    if samples[0][3] != 0 or samples[-1][2] > writes[-1][2]:
        raise ValueError('Invalid sampled range')
    intervals = bounds(samples)
    xrun = any(s[-1] == XRUN for s in samples)
    if xrun != starve or (starve and samples[-1][2:5] != (8*CAPACITY, 8*CAPACITY, XRUN)):
        raise ValueError('Unexpected XRUN outcome')
    if not starve and samples[-1][3] < 57600:
        raise ValueError('Missing tail coverage')
    return dict(samples=len(samples), lastHw=samples[-1][3], xrun=xrun,
                minObserved=min(r[2]-r[3] for r in samples),
                minBound=min(r[2] for r in intervals), maxSpanUs=max(r[3] for r in intervals),
                maxWriteGapUs=max(b[0]-a[1] for a, b in zip(writes, writes[1:]))), samples


def paired(path):
    result, samples = parse(path.with_suffix('.status'))
    intervals = bounds(samples)
    positions = direct(path.parent.parent, path, path.with_suffix('.txt'))
    audio = summarize(path, positions)
    result.update({k: audio[k] for k in ('passed', 'calibrated')})
    if 'unresolved' in audio:
        result['unresolved'] = True
    else:
        rows = positions['cases']
        result['copies'] = [compare(samples, rows, first) for first in (5, 32)]
        result['fill66'] = audio['fill66']
        result['shifts'] = [dict(block=r['block'], frames=r['frames'],
                                 **crossing(intervals, r['block'])) for r in rows]
    return result


def analyze(root):
    results = {}
    for mode in ('trace', 'silent'):
        results[mode+'-starve'] = parse(root/(mode+'-starve.txt'), True)[0]
    for mode in ('trace', 'wav', 'silent'):
        for i in range(1, 5):
            name = f'alsa-{mode}-{i}'
            path = root/(name+'.json')
            results[name] = paired(path)
    return results


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
