"""Compare API 33 edge shapes before and after a hypothetical late frame insertion."""
import argparse
import json
from pathlib import Path

import numpy as np

from android_edges import PERIOD, inspect
from android_plateaus import calibration, recordings
from virtio_fill import control
from virtio_template import read


def edges(raw, start, levels, minimum):
    # 不使用疑似填充区间。只取周期内部相邻电平交界前后各一个样本。
    changes = np.diff(levels.astype(float))
    keep = np.flatnonzero(abs(changes) >= minimum)
    if not len(keep):
        raise ValueError('No usable edges')
    centers = start + 8*(keep+1)
    samples = raw[centers[:, None] + [-1, 0]]
    if not np.array_equal(samples[:, :, 0], samples[:, :, 1]):
        raise ValueError('Stereo edge mismatch')
    fractions = (samples[:, :, 0] - levels[keep, None]) / changes[keep, None]
    return centers, fractions


def errors(previous, current, delta, *, inserted=False):
    # 假设 48 kHz 和 44.1 kHz 的比值决定相位。前周期电平每 8 帧一次，
    # 在 160 帧周期中覆盖 20 种相位。用相邻两档线性插值预测后一周期。
    frames, values = previous
    centers, observed = current
    phase = (frames-frames[0])*147 % 160
    bins = [values[phase == i] for i in range(0, 160, 8)]
    if not all(len(group) for group in bins):
        raise ValueError('Incomplete phase coverage')
    table = np.array([np.median(group, axis=0) for group in bins])
    # 反例只改变观测位置，保留同源无位移录音中已经形成的跳变。
    offsets = centers - frames[0] + (delta if inserted else 0)
    scores = []
    for adjustment in (0, delta):
        index, part = divmod((offsets-adjustment)*147 % 160, 8)
        weight = part[:, None]/8
        prediction = table[index]*(1-weight) + table[(index+1) % 20]*weight
        scores.append(float(np.mean(abs(prediction-observed))))
    return scores


def track(raw, values, groups, minimum):
    # 以先前的跳变重心检查相邻步长。待机后有一遍整体起点差一帧，
    # 对两个可行的整段位置分别计算，不逐周期挑选最有利的位置。
    changes = {g['block']: g['nearest'] for g in inspect(raw, values, groups)['gaps']}
    if any(d is None or d <= 0 for d in changes.values()):
        raise ValueError('Unresolved spacing')
    variants = []
    for first in range(groups[0][0], groups[0][1]+1):
        start = first
        rows = []
        for i, (low, high) in enumerate(groups):
            block = i*PERIOD
            if i:
                start += PERIOD + changes.get(block, 0)
            if not low <= start <= high:
                break
            rows.append(edges(raw, start, values[block//8:(block+PERIOD)//8], minimum))
        else:
            variants.append(rows)
    if not variants:
        raise ValueError('No consistent alignment')
    return changes, variants


def tinyplay(root, minimum):
    # 直接送给虚拟声卡的参考信号未经过应用音量缩放。只检查两侧整周期
    # 都在同一段信号内的边界，不用静音校准，保留不可定位的录音。
    levels = control()[::8, 0].astype(float)
    results = {}
    for path in sorted((root/'android-virtio').glob('p*-n*.json')):
        report, raw = read(root, path)
        if 'unresolved' in report:
            results[path.stem] = dict(unresolved=report['unresolved'])
            continue
        period = report['period']
        changes = report['candidates'] + report.get('otherShifts', [])
        rows = []
        for change in changes:
            block, start, delta = change['block'], change['start'], change['frames']
            if not any(lo <= block-period and block+period <= lo+24000 for lo in (4800, 33600)):
                continue
            before = levels[(block-period)//8:block//8]
            after = levels[block//8:(block+period)//8]
            scores = errors(edges(raw, start-period, before, minimum),
                            edges(raw, start+delta, after, minimum), delta)
            rows.append(dict(block=block, frames=delta, observed=np.round(scores, 6).tolist()))
        results[path.stem] = dict(excluded=len(changes)-len(rows), cases=rows)
    return results


def analyze(root, minimum):
    values = calibration(root)
    cases, steady = [], []
    count = 0
    for path, raw, copies in recordings(root, values):
        tracks = {key: track(raw, values, list(groups), minimum) for key, groups in copies}
        for name, (changes, variants) in tracks.items():
            other, controls = tracks['split' if name == 'single' else 'single']
            for i in range(1, len(variants[0])):
                block = i*PERIOD
                delta = changes.get(block, 0)
                measured = [errors(v[i-1], v[i], delta) for v in variants]
                if not delta:
                    count += 1
                    steady.extend(a for a, _ in measured)
                    continue
                if block in other:
                    raise ValueError('Missing continuous control')
                simulated = [errors(v[i-1], v[i], delta, inserted=True) for v in controls]
                cases.append(dict(recording=str(path.relative_to(root)), playback=name,
                                  block=block, frames=delta,
                                  observed=np.round(measured, 6).tolist(),
                                  lateControl=np.round(simulated, 6).tolist()))
    return dict(minimum=minimum, continuous=count, continuousRange=[
        round(min(steady), 6), round(max(steady), 6)], cases=cases, tinyplay=tinyplay(root, minimum))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--minimum', type=int, choices=[20, 30], default=30)
    args = parser.parse_args()
    print(json.dumps(analyze(args.root, args.minimum), indent=2))
