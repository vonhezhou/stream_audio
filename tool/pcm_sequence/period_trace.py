"""Localize common timing shifts in two captures of the same direct write."""
import argparse
import json
from pathlib import Path

import numpy as np
from scipy.signal import resample_poly

from android_wave import locate, reference


def trace(signal, period, playback=None):
    # 以已知写入起点分块，不按回采异常重新分段。两端各留 32 帧避开滤波过渡。
    expected = reference()
    windows = []
    # 单次原生写入有固定前导和间隔。两次插件播放各自从第 0 帧算起。
    copies = enumerate((4800, 33600)) if playback is None else [(playback, 0)]
    for copy, start in copies:
        for boundary in range(0, start + len(expected), period):
            left = max(start, boundary) + 32
            right = min(start + len(expected), boundary + period) - 32
            if right - left < 300:
                continue
            offset, score = locate(signal, expected, left - start, right - start)[copy]
            if score < .95:
                raise ValueError(f'Unreliable match at source block {boundary}')
            windows.append((boundary, offset - start, score))
    if len(windows) < 2:
        raise ValueError('Insufficient matched periods')
    changes = []
    for (prev, old, _), (now, new, _) in zip(windows, windows[1:]):
        if old != new:
            changes.append(dict(previousBlock=prev, block=now, delta=new-old))
    return dict(periods=len(windows), minimumScore=min(row[2] for row in windows),
                initialOffset=windows[0][1], changes=changes)


def compare(first, second, period):
    # 两个采集客户端的录制起点不同，只比较相对位移，不校正中途的插帧。
    traces = [trace(channel, period) for data in (first, second) for channel in data.T]
    common = all(item['changes'] == traces[0]['changes'] for item in traces)
    return dict(period=period, sameChanges=common, captures=traces)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('first', type=Path)
    parser.add_argument('second', type=Path)
    parser.add_argument('--period', type=int, required=True)
    parser.add_argument('--second-rate', type=int, choices=[44100, 48000], default=48000)
    args = parser.parse_args()
    if not 364 <= args.period <= 4800:
        parser.error('Expected an output period of 364 to 4800 frames')

    def read(path):
        return np.fromfile(path, '<i2').reshape(-1, 2).astype(float)

    second = read(args.second)
    if args.second_rate == 44100:
        second = resample_poly(second, 160, 147, axis=0)
    report = compare(read(args.first), second, args.period)
    print(json.dumps(report, indent=2))
    if not report['sameChanges']:
        raise SystemExit('Captures disagree')
