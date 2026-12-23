"""Compare observed user CPU plateaus with nominal 512-frame render times."""
import argparse
import json
from pathlib import Path

from process_activity import plateaus, sample_file
from render_phase import compare, render_offsets
from sequence_timing import read_trace


def origin6(offsets):
    # 中位数用整数求和，避免墙钟微秒放大六倍后超出浮点精确整数范围。
    ordered = sorted(t for _, t in offsets)
    n = len(ordered)
    return ordered[(n-1)//2] + ordered[n//2]


def ticks(begin, end, origin):
    # 与 render_offsets 共用三分之一微秒。绝对墙钟乘 3 后仍用整数，
    # 偶数个样本的中位数可能为半单位，因此再乘 2。两端均含。
    first = -((origin - 6*begin) // 64000)
    last = (6*end - origin) // 64000
    return list(range(first, last+1))


def bracket(rows, begin, end):
    # 前后两次不同读数包住计数不变的区间。缺采样不能直接扩大窗口。
    first, = [i for i, r in enumerate(rows) if r[2] == begin]
    last, = [i for i, r in enumerate(rows) if r[1] == end]
    if first == 0 or last+1 >= len(rows) or first >= last:
        raise ValueError('Incomplete activity bracket')
    a, b = rows[first-1], rows[last+1]
    if not a[3] < rows[first][3] == rows[last][3] < b[3]:
        raise ValueError('No enclosing counter advances')
    if begin-a[2] > 5000 or b[2]-rows[last][2] > 5000:
        raise ValueError('Activity bracket crosses sampling hole')
    return a[1], b[2]


def analyze(directory):
    events, lines = read_trace(directory)
    pid = events[0]['pid']
    start, = [int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')]
    end = max(int(l.split()[4]) for l in lines if l.startswith('PCM_RENDER '))
    with sample_file(directory) as source:
        samples = source.readlines()
    spans = plateaus(samples, pid, start, end, minimum_us=10667)['userUnchanged']
    report = compare(directory)
    if report['missing'] is None:
        raise ValueError('Missing source tags')
    missing = []
    for gap in report['missing']:
        first, count = gap['first'], gap['frames']
        if first % 512 or count % 512:
            raise ValueError('Partial render quantum')
        missing.extend(range(first//512, (first+count)//512))
    offsets = render_offsets(lines)
    center = origin6(offsets)
    windows = []
    if spans:
        rows = [tuple(map(int, line.split())) for line in samples]
        for a, b in spans:
            left, right = bracket(rows, a, b)
            windows.append(dict(inside=ticks(a, b, center), outer=ticks(left, right, center),
                                beginUs=a, endUs=b, outerUs=[left, right]))
    result = dict(pid=pid, missing=missing, windows=windows)
    # 只对晚于所有外窗的缺帧检查最早相位，不能从一次相邻偏差反推故障原因。
    if windows:
        last = windows[-1]['outerUs'][1]
        earliest = min(t for _, t in offsets)
        result['afterLast'] = [
            dict(tick=k, medianDelayUs=round((center+k*64000-6*last)/6, 1),
                 earliestDelayUs=round((earliest+k*32000-3*last)/3, 1))
            for k in missing if center+k*64000 > 6*last]
    pause = directory/'pause.json'
    if pause.exists():
        signal = json.loads(pause.read_text())
        if signal['pid'] != pid or not start <= signal['beginUs'] < signal['endUs'] <= end:
            raise ValueError('Invalid pause window')
        result['pause'] = ticks(signal['beginUs'], signal['endUs'], center)
    return result


def replay(root):
    results = {}
    for group in ('brief-pause', 'overload', 'process-activity'):
        for path in sorted((root/group).rglob('activity.log.gz')):
            name = str(path.parent.relative_to(root))
            try:
                results[name] = analyze(path.parent)
            except ValueError as error:
                if str(error) != 'Missing playback start':
                    raise
                results[name] = dict(invalid=str(error))
    return results


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(replay(parser.parse_args().root), indent=2))
