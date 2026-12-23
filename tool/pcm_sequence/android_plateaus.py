"""Locate both playbacks by exact central samples, without using target offsets."""
import argparse
import gzip
import json
from pathlib import Path

import numpy as np

from android_packets import PERIOD
from android_wide import SPLIT
from android_wave import reference
from virtio_template import read


def calibration(root):
    # 独立录音决定经系统音量量化后的参考值。仅此录音使用已有偏移提取信号。
    report, data = read(root, root/'android-virtio/noaudio-split.json')
    trace = report['channels'][0]['trace']
    indices = np.arange(len(reference())) + trace['initialOffset']
    for row in trace['changes']:
        indices[row['block']:] += row['delta']
    core = data[indices].reshape(-1, 8, 2)[:, 2:6]
    if not np.all(core == core[:, :1, :1]):
        raise ValueError('Unstable calibration samples')
    return core[:, 0, 0]


def matches(data, values):
    """Return all consecutive ranges of matching start frames, inclusive."""
    if data.ndim != 2 or data.shape[1] != 2 or not len(values):
        raise ValueError('Expected stereo capture and nonempty reference')
    # 先用幅度较大的样本和两个锚点筛掉静音，再核对整周期两声道。
    anchor = int(np.argmax(np.abs(values.astype(int))))
    starts = np.flatnonzero(data[:, 0] == values[anchor]) - (8*anchor+2)
    starts = starts[(starts >= 0) & (starts + len(values)*8 <= len(data))]
    for j in (0, len(values)//2):
        starts = starts[data[starts+8*j+2, 1] == values[j]]
    ranges = []
    for start in starts.tolist():
        core = data[start:start+8*len(values)].reshape(-1, 8, 2)[:, 2:6]
        if not np.all(core == values[:, None, None]):
            continue
        if ranges and ranges[-1][1] == start-1:
            ranges[-1][1] = start
        else:
            ranges.append([start, start])
    return ranges


def capture(path):
    return np.frombuffer(gzip.decompress(path.read_bytes()), '<i2').reshape(-1, 2)


def scan(raw, values):
    return [matches(raw, values[i:i+PERIOD//8]) for i in range(0, len(values), PERIOD//8)]


def bounds(groups):
    # 相邻起点若都能匹配，保留所有可能的步长，不按已有轨迹选解。
    result = []
    for i, (low, high) in enumerate(groups):
        if i:
            before, after = groups[i-1]
            result.append((i*PERIOD, low-after-PERIOD, high-before-PERIOD))
    return result


def seam(data, groups, values):
    # 接缝恰在电平跳变前一帧。所有候选都要检查，不能只挑一个最平滑的位置。
    period, local = divmod(SPLIT, PERIOD)
    low, high = groups[period]
    left, right = values[SPLIT//8:SPLIT//8+2]
    if left >= right:
        raise ValueError('Expected increasing seam fixture')
    rows = []
    for start in range(low+local, high+local+1):
        window = data[start-2:start+4].astype(int)
        ok = (window.shape == (6, 2) and np.all(window[0] == left)
              and np.all(window[-1] == right) and np.all(np.diff(window, axis=0) >= 0))
        rows.append(dict(frame=start, monotone=bool(ok), stereoEqual=bool(
            np.array_equal(window[:, 0], window[:, 1])), samples=window[:, 0].tolist()))
    return rows


def audit(groups, report, data, values):
    steps = bounds(groups)
    fixed = [[block, low, high] for block, low, high in steps if low > 0 or high < 0]
    ambiguous = [[i*PERIOD, low, high] for i, (low, high) in enumerate(groups) if low != high]
    # 最后才对照原有定位，不因符合其中一个声道就忽略另一个。
    for channel in report['channels']:
        trace = channel['trace']
        offset = trace['initialOffset']
        changes = {row['block']: row['delta'] for row in trace['changes']}
        for i, (low, high) in enumerate(groups):
            block = i*PERIOD
            offset += changes.pop(block, 0)
            if not low <= offset+block <= high:
                raise ValueError(f'Period trace outside exact matches at {block}')
        if changes:
            raise ValueError('Unmatched trace change')
    return dict(start=groups[0], periods=len(groups), ambiguous=ambiguous,
                seam=seam(data, groups, values),
                definite=fixed, reportedChanges=len(report['channels'][0]['trace']['changes']))


def recordings(root, values):
    for group, count in [('android-order', 4), ('android-frame', 12), ('android-standby', 4)]:
        paths = sorted(p for p in (root/group).iterdir() if p.name.endswith(('forward', 'reverse')))
        if len(paths) != count:
            raise ValueError(f'Incomplete group: {group}')
        for path in paths:
            data = capture(path/'capture.s16le.gz')
            periods = scan(data, values)
            if any(len(row) != 2 for row in periods):
                raise ValueError(f'Expected exactly two copies per period: {path}')
            order = ('split', 'single') if path.name.endswith('reverse') else ('single', 'split')
            yield path, data, zip(order, zip(*periods))


def analyze(root):
    values = calibration(root)
    output = {}
    for path, data, copies in recordings(root, values):
        output[str(path.relative_to(root))] = {
            name: audit(list(groups), json.loads((path/(name+'.json')).read_text()), data, values)
            for name, groups in copies}
    # 早期录音另有低相关与重叠，保留所有缺少或多出候选的周期。
    checked = scan(capture(root/'android-wave/checked.s16le.gz'), values)
    return dict(calibration='noaudio-split', centersPerChannel=len(values)*4, recordings=output,
                checkedExceptions=[[i*PERIOD, row] for i, row in enumerate(checked) if len(row) != 2])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
