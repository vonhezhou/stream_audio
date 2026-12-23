"""Audit stereo step edges and estimate period spacing independently of old traces."""
import argparse
import json
from pathlib import Path

import numpy as np

from android_plateaus import PERIOD, calibration, recordings


def transitions(samples, values):
    # 每次跳变从前一电平的第 6 帧到下一电平的第 3 帧，覆盖中间匹配遗漏的四帧。
    x = samples.reshape(len(values), 8, 2).astype(int)
    edges = np.concatenate((x[:-1, 5:], x[1:, :3]), axis=1)
    left, right = values[:-1].astype(int), values[1:].astype(int)
    if not np.array_equal(edges[:, :, 0], edges[:, :, 1]):
        raise ValueError('Stereo mismatch at transition')
    y = edges[:, :, 0]
    if not np.array_equal(y[:, 0], left) or not np.array_equal(y[:, -1], right):
        raise ValueError('Transition endpoints changed')
    delta = right-left
    steps = np.diff(y, axis=1)
    if np.any(steps*np.sign(delta[:, None]) != np.abs(steps)):
        raise ValueError('Non-monotone transition')
    # 一阶差分归一化后，以理想跳变所在间隔为零计算重心。小幅跳变只查形状。
    strong = np.abs(delta) >= 100
    return (steps[strong] @ np.arange(-2, 3)) / delta[strong]


def spacing(previous, current):
    # 用全部强跳变两两作差的外包区间，不以最优候选或中位数排除反例。
    low = current[0]-previous[1]-PERIOD
    high = current[1]-previous[0]-PERIOD
    nearest = int(round(low))
    estimate = nearest if nearest-0.5 < low and high < nearest+0.5 else None
    return dict(range=[round(float(low), 6), round(float(high), 6)], nearest=estimate)


def envelope(samples):
    """Input includes three samples of source on each side of a displacement."""
    if len(samples) < 11:
        return None
    values = samples.astype(int)
    excess = values-values.clip(-2, 2)
    # Check both approaches to the low-amplitude region without assuming its phase.
    for side in (excess[:6], excess[-6:][::-1]):
        if np.any(side*side[0] < 0) or np.any(np.diff(np.abs(side), axis=0) > 0):
            return False
    return not np.any(excess[5:-5])


def inspect(raw, values, groups):
    # 一律从最早候选取样。绝对位置加上有符号重心后再比较相邻周期。
    extent = []
    strong = 0
    joins = 0
    gaps = []
    for i, (start, _) in enumerate(groups):
        offset = i*PERIOD
        levels = values[offset//8:(offset+PERIOD)//8]
        phase = transitions(raw[start:start+8*len(levels)], levels)
        if not len(phase):
            raise ValueError('Missing strong transition')
        strong += len(phase)
        extent.append((start+phase.min(), start+phase.max()))
        if i:
            gap = spacing(*extent[-2:])
            if gap['nearest'] != 0:
                before = groups[i-1][0]+PERIOD
                gaps.append(dict(block=offset, **gap,
                                 envelope=envelope(raw[before-3:start+3])))
            if start == groups[i-1][0]+PERIOD:
                transitions(raw[start-8:start+8], values[offset//8-1:offset//8+1])
                joins += 1
    return dict(inside=len(values)-len(groups), contiguous=joins,
                strongInside=strong, gaps=gaps)


def analyze(root):
    values = calibration(root)
    results = {}
    for path, raw, copies in recordings(root, values):
        results[str(path.relative_to(root))] = {
            name: inspect(raw, values, groups) for name, groups in copies}
    return results


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
