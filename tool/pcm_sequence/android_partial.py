"""Test whether partial API 33 shifts complete 66 frames from a packet subdivision."""
import argparse
from collections import Counter
import json
from pathlib import Path

from android_modes import grid_segments
from android_packet_position import direct_rows, point
from android_packets import PERIOD, UNIT, packet_index
from virtio_template import read


def subdivisions(sizes):
    # 只按包长恢复双周期包的内部起点。首相位必须同时满足整段每个包末的取整。
    starts = {}
    for start, residuals in grid_segments(sizes):
        low, high = max(residuals), 146 + min(residuals)
        if low > high:
            continue
        for i, residual in enumerate(residuals[:-1], start):
            if sizes[i] > 558:
                starts[i] = sorted({(phase + 512*160 - residual)//147 for phase in (low, high)})
            else:
                starts[i] = []
    return starts


def classify(edges, starts, end, delta):
    if delta < 0 or delta > end or end >= edges[-1]:
        raise ValueError('Invalid displacement')
    index, offset, _ = point(edges, end-delta)
    if index not in starts:
        return 'outside'
    # 预测只看位移开始前的位置，零位移也用同一规则。单独保留未确定的内部边界。
    offsets = {offset}
    if starts[index]:
        offsets = {offset-b if offset >= b else offset for b in starts[index]}
    predictions = {UNIT-o if 0 < o < UNIT else 0 for o in offsets}
    if len(predictions) != 1:
        return 'ambiguous'
    predicted = predictions.pop()
    if not predicted:
        return 'away'
    return 'match' if delta % UNIT == predicted else 'other'


def analyze(root):
    result = {}
    for folder, prefixes in [('android-modes', ('wav', 'repeat', 'silent', 'back')),
                             ('android-alsa', ('alsa-trace', 'alsa-wav', 'alsa-silent'))]:
        for prefix in prefixes:
            counts = Counter()
            exceptions = []
            unresolved = []
            for i in range(1, 5):
                path = root/folder/f'{prefix}-{i}.json'
                report, raw = read(root, path)
                if report['period'] != PERIOD:
                    raise ValueError('Unexpected period')
                lines = path.with_suffix('.txt').read_text().splitlines()
                edges, _ = packet_index(lines, len(raw))
                starts = subdivisions([int(line.split()[1]) for line in lines])
                if 'unresolved' in report:
                    unresolved.append(path.stem)
                    continue
                for block, end, _, delta in direct_rows(report):
                    state = classify(edges, starts, end, delta)
                    kind = 'steady' if not delta else 'partial' if delta % UNIT else 'full'
                    counts[kind+'_'+state] += 1
                    if kind == 'partial' and state != 'match':
                        exceptions.append(dict(name=path.stem, block=block, delta=delta,
                                               before=point(edges, end-delta),
                                               after=point(edges, end), state=state))
            result[prefix] = dict(counts=dict(sorted(counts.items())),
                                  unresolved=unresolved, exceptions=exceptions)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
