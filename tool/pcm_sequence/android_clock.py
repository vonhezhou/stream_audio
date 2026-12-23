"""Relate API 33 guest hw_ptr to host packet timestamps using round trips."""
import argparse
from bisect import bisect_right
import gzip
import json
from pathlib import Path

import numpy as np

from android_alsa import bracket, parse
from android_packet_position import direct_rows
from android_packets import PERIOD, packet_index
from virtio_fill import diagnose


def offset(pings, first, last):
    # 时钟均向下取整至微秒。保留所有往返可同时满足的范围，不假设双向延迟相等。
    if not pings or pings[0][1] > first or pings[-1][1] < last:
        raise ValueError('Missing clock coverage')
    if any(start > end for start, _, end in pings) or any(
            a[2] > b[0] or a[1] >= b[1] for a, b in zip(pings, pings[1:])):
        raise ValueError('Clock order')
    low = max(start-guest-1 for start, guest, _ in pings)
    high = min(end-guest+1 for _, guest, end in pings)
    if low >= high:
        raise ValueError('Inconsistent clock offsets')
    return low, high


def relative(stamp, window, limits):
    return stamp-window[1]-limits[1], stamp+1-window[0]-limits[0]


def causal(stamp, window, pings):
    # 不插值。用早于播放头区间的最近一次发送和晚于区间的首次接收时间包围真实时刻。
    before = [start for start, guest, _ in pings if guest < window[0]]
    after = [end for _, guest, end in pings if guest >= window[1]]
    if not before or not after:
        raise ValueError('Missing causal bracket')
    return stamp-after[0]-1, stamp+1-before[-1]


def analyze(base):
    _, samples = parse(base.with_suffix('.status'))
    clocks = [tuple(map(int, line.split())) for line in base.with_suffix('.clock').read_text().splitlines()]
    limits = offset(clocks, samples[0][0], samples[-1][1])
    lines = base.with_suffix('.txt').read_text().splitlines()
    raw = np.frombuffer(gzip.decompress(base.with_suffix('.s16le.gz').read_bytes()), '<i2').reshape(-1, 2)
    edges, _ = packet_index(lines, len(raw))
    report = diagnose(raw, PERIOD)
    if 'unresolved' in report or report['period'] != PERIOD:
        raise ValueError('Unresolved period')
    rows = []
    for block, lo, hi, delta in direct_rows(report):
        if delta < 0 or lo != hi or not 0 <= lo-delta <= hi < edges[-1]:
            raise ValueError('Invalid shift')
        # 用位移开始处的包。零位移时取相同源交界后的第一个样本。
        index = bisect_right(edges, lo-delta)
        stamp = int(lines[index].split()[0])
        windows = [bracket(samples, block+k*PERIOD) for k in (0, 1, 2)]
        times = [relative(stamp, w, limits) for w in windows]
        coarse = [causal(stamp, w, clocks) for w in windows]
        rows.append(dict(block=block, delta=delta, packet=index,
                         offsetModelUs=times, causalUs=coarse))
    if len(rows) != 42:
        raise ValueError('Incomplete pair of signals')
    return dict(offsetUs=limits, pings=len(clocks), rows=rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bases', type=Path, nargs='+')
    args = parser.parse_args()
    print(json.dumps({b.name: analyze(b) for b in args.bases}, indent=2))
