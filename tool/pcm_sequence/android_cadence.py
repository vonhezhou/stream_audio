"""Compare packet timing with every independently located API 33 period boundary."""
import argparse
from bisect import bisect_left
from collections import Counter
import json
from pathlib import Path

from android_edges import inspect
from android_packets import PERIOD, packet_index
from android_plateaus import calibration, recordings


def neighborhood(edges, packets, low, high):
    # 既有录音中一部分信号从包末后一帧开始。检查包边界至其后两帧，
    # 不在邻近范围搜索最佳波形，也不选择对某种原因最有利的周期候选。
    left = bisect_left(edges, low-2)
    right = bisect_left(edges, high+1)
    if left == right:
        return None
    if left == 0 or right != left+1:
        raise ValueError('Missing predecessor or ambiguous packet boundary')
    stamp, frames = packets[left]
    elapsed = stamp-packets[left-1][0]
    if not 0 < elapsed <= 1000000:
        raise ValueError('Invalid packet interval or standby break')
    # 48 kHz × 微秒，保留千分之一帧。时间戳只对应回采包。
    offsets = [low-edges[left], high-edges[left]]
    return dict(packet=left, offsets=offsets, certain=0 <= offsets[0] and offsets[1] <= 2,
                elapsedUs=elapsed, frames=frames, residual=(elapsed*48-frames*1000)/1000)


def analyze(root):
    values = calibration(root)
    result = {}
    for path, raw, copies in recordings(root, values):
        lines = (path/'packets.txt').read_text().splitlines()
        edges, _ = packet_index(lines, len(raw))
        packets = [tuple(map(int, line.split())) for line in lines]
        tracks = {}
        for name, groups in copies:
            groups = list(groups)
            shifts = {g['block']: g['nearest'] for g in inspect(raw, values, groups)['gaps']}
            rows = []
            for i, (low, high) in enumerate(groups[1:], 1):
                delta = shifts.get(i*PERIOD, 0)
                if delta is None or delta < 0:
                    raise ValueError('Unresolved period displacement')
                rows.append((delta, neighborhood(edges, packets, low, high)))
            tracks[name] = rows
        counts = Counter()
        cases = []
        for name, rows in tracks.items():
            other = tracks['single' if name == 'split' else 'split']
            for i, (delta, hit) in enumerate(rows):
                kind = 'shift' if delta else 'steady'
                state = 'away' if not hit else ('near' if hit['certain'] else 'ambiguous')
                counts[kind+'_'+state] += 1
                if delta or hit:
                    cases.append(dict(playback=name, block=(i+1)*PERIOD, delta=delta,
                                      observed=hit, pairedDelta=other[i][0], paired=other[i][1]))
        result[str(path.relative_to(root))] = dict(counts=counts, cases=cases)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
