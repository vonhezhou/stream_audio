"""Audit fixed API 33 wide windows against known mixer-period displacements."""
import argparse
import gzip
import json
from pathlib import Path

import numpy as np

from android_packets import PERIOD, analyze
from android_wave import reference
from virtio_template import learn, read

SPLIT = 11999
WIDTH = 6000
LEFT, RIGHT = SPLIT - WIDTH, SPLIT + WIDTH


def fixed_scores(data, source, offset, shifts, width=WIDTH):
    # 仅映射固定源坐标，不重新搜索起点或改写录音。窗前的位移只决定起点。
    indices = np.arange(LEFT, RIGHT) + offset
    previous = 0
    for block, frames in shifts:
        if block <= previous or block % PERIOD or frames <= 0 or block >= len(source):
            raise ValueError('Invalid period displacement')
        previous = block
        indices[max(0, block-LEFT):] += frames
    if indices[0] < 0 or indices[-1] >= len(data):
        raise ValueError('Incomplete mapped window')
    result = []
    for start in range(0, RIGHT-LEFT, width):
        samples = data[indices[start:start+width]].astype(float)
        expected = source[LEFT+start:LEFT+start+width]
        norm = np.linalg.norm(samples, axis=0) * np.linalg.norm(expected)
        scores = (samples * expected[:, None]).sum(axis=0) / np.maximum(norm, 1.)
        result.append(round(float(min(scores)), 6))
    return result


def audit(directory, template):
    # analyze 从原始双声道重算并核对两遍的周期轨迹与原始窗口。
    pairs = analyze(directory, template)
    data = np.frombuffer(gzip.decompress((directory/'capture.s16le.gz').read_bytes()),
                         '<i2').reshape(-1, 2)
    source = reference()
    result = {}
    for mode in ('single', 'split'):
        report = json.loads((directory/(mode+'.json')).read_text())
        index = int((mode == 'split') != directory.name.endswith('reverse'))
        windows = [row['windows'][str(WIDTH)] for row in report['channels']]
        scores = [min(w[key][index][1] for w in windows) for key in ('before', 'after')]
        raw_delta = [w['shift'][index] for w in windows]
        trace = report['channels'][0]['trace']
        all_shifts, supported, unknown = [], [], []
        for row in pairs:
            if row['playback'] != mode:
                continue
            block, frames = row['block'], row['frames']
            all_shifts.append((block, frames))
            if block >= RIGHT:
                continue
            match = row['observed']['comparison']
            if block <= LEFT or (match and match['consistent']):
                supported.append((block, frames))
            else:
                unknown.append((block, frames))
        inside = [(b, n) for b, n in all_shifts if LEFT < b < RIGHT]
        offset = trace['initialOffset']
        tiles = fixed_scores(data, source, offset, all_shifts, 240)
        result[mode] = dict(rawMinimum=scores, rawDelta=raw_delta,
                            rawPassed=min(scores) >= .95 and not any(raw_delta),
                            inside=inside, unconfirmed=unknown,
                            templateOnly=fixed_scores(data, source, offset, supported),
                            allOffsets=fixed_scores(data, source, offset, all_shifts),
                            weakestTile=dict(start=LEFT + tiles.index(min(tiles))*240,
                                             score=min(tiles)))
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    root = parser.parse_args().root
    control, raw = read(root, root/'android-virtio/p768-n4.json')
    template = learn([raw[c['start']:c['start']+c['frames']] for c in control['candidates']])
    groups = {'android-frame': 12, 'android-order': 4, 'android-standby': 4}
    reports = {}
    for group, count in groups.items():
        paths = sorted(p for p in (root/group).iterdir() if p.name.endswith(('forward', 'reverse')))
        if len(paths) != count:
            raise ValueError(f'Unexpected recording set for {group}')
        for path in paths:
            reports[str(path.relative_to(root))] = audit(path, template)
    print(json.dumps(reports, indent=2))
