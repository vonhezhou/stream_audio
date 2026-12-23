"""Replay the API 33 tinyplay audio-option comparison from stereo captures."""
import argparse
from collections import Counter
import json
from pathlib import Path

from android_packet_position import direct
from android_packets import PERIOD, packet_index


def grid_runs(sizes):
    # 512 帧 × 48000/44100，用 1/147 帧为单位累积，避免每个包单独取整。
    # 必须存在一个全段共用的取整起点，故累计余差的极差须严格小于一帧。
    return [dict(packets=len(r)-1, span147=max(r)-min(r)) for _, r in grid_segments(sizes)]


def grid_segments(sizes):
    residuals = [0]
    for index, size in enumerate([*sizes, 0]):
        if size in (557, 558, 1114, 1115):
            step = (1 if size <= 558 else 2)*512*160
            residuals.append(residuals[-1] + 147*size - step)
        elif len(residuals) > 1:
            yield index+1-len(residuals), residuals
            residuals = [0]


def summarize(path, positions=None):
    # direct 先从录音重新计算诊断结果，要求与存档完全匹配。
    if positions is None:
        positions = direct(path.parent.parent, path, path.with_suffix('.txt'))
    report = json.loads(path.read_text())
    if report['period'] != PERIOD:
        raise ValueError('Unexpected tinyplay period')
    lines = path.with_suffix('.txt').read_text().splitlines()
    packet_index(lines, report['frames'])
    sizes = [int(line.split()[1]) for line in lines]
    channels = report['channels']
    calibrated = all(c.get('calibration', {}).get('passed') for c in channels)
    passed = calibrated and all(
        not any(w['shift']) and min(s for _, s in w['before'] + w['after']) >= .95
        for c in channels for w in c['windows'].values())
    if int(path.with_suffix('.exit').read_text()) != int(not passed):
        raise ValueError(f'Control exit mismatch: {path}')
    # 包长集合取自先前的独立录音，不按新样本调整。包含首尾短包。
    runs = grid_runs(sizes)
    result = dict(packets=len(sizes), common=sum(r['packets'] for r in runs), grids=runs,
                  calibrated=int(calibrated), passed=int(passed))
    if 'unresolved' in positions:
        return dict(result, unresolved=1)
    matched = {c['block'] for c in report['candidates'] if c['signature']['matched']}
    first = sum(c['block'] < 33600 for c in positions['cases'])
    return dict(result, resolved=1, **positions['counts'],
                firstCopy=first, secondCopy=len(positions['cases'])-first,
                fill66=sum(c['block'] in matched for c in positions['cases']))


def analyze(root):
    result = {}
    for mode in ('silent', 'wav', 'back', 'repeat'):
        rows = [summarize(root/f'{mode}-{i}.json') for i in range(1, 5)]
        counts = Counter()
        for row in rows:
            counts.update({k: n for k, n in row.items() if k != 'grids'})
        result[mode] = dict(runs=rows, totals=dict(counts))
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
