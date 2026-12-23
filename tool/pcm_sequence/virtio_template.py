"""Cross-check short positive shifts against a separate end-aligned stereo control."""
import argparse
import gzip
import json
from pathlib import Path

import numpy as np

from virtio_fill import diagnose, signature


def learn(gaps):
    # 仅使用固定周期直接写入的完整填充，按右端相位分组，不向目标录音拟合。
    if not gaps or any(len(g) != 48 or not signature(g)['matched'] for g in gaps):
        raise ValueError('Expected full 48-frame spectral controls')
    positions = np.arange(-48 + 4, -4) % 8
    cores = np.array([g[4:-4] for g in gaps])
    return np.array([np.median(cores[:, positions == k], axis=(0, 1)) for k in range(8)])


def compare(gap, template):
    core = gap[4:-4].astype(float)
    if len(core) < 8:
        return None
    positions = np.arange(-len(gap) + 4, -4)
    errors = [float(np.max(np.abs(core - template[(positions + k) % 8]))) for k in range(8)]
    # 只允许固定相位命中，其他七相作为反例，禁止按最优相位移动边界。
    unique = errors[0] <= 1 and min(errors[1:]) > 1
    stereo = bool(np.any(np.abs(core[:, 0] - core[:, 1]) == 2))
    return dict(coreFrames=len(core), maxError=errors[0], alternateMin=min(errors[1:]),
                stereo=stereo, consistent=unique and stereo and bool(np.max(np.abs(core)) == 2))


def stereo_phase(gap, template):
    """Compare stereo difference at a fixed end phase without trimming edges."""
    if gap.ndim != 2 or gap.shape[1] != 2 or template.shape != (8, 2):
        raise ValueError('Expected stereo samples and an eight-frame template')
    # 先提升精度，避免 s16le 相减时溢出。共同的单声道过渡分量相消。
    values = gap.astype(float)
    delta = values[:, 0] - values[:, 1]
    nonzero = int(np.count_nonzero(delta))
    if len(gap) < 8 or not nonzero:
        return dict(nonzero=nonzero, fixed=None, alternateMax=None)
    pattern = template.astype(float)
    difference = pattern[:, 0] - pattern[:, 1]
    if not np.any(difference):
        raise ValueError('Expected a stereo difference in the control')
    # 不完整周期的各个相位能量不同，逐相归一化后再对照。
    indices = np.arange(-len(gap), 0) + np.arange(8)[:, None]
    phases = difference[indices % 8]
    scores = (phases @ delta) / (np.linalg.norm(phases, axis=1) * np.linalg.norm(delta))
    return dict(nonzero=nonzero, fixed=round(float(scores[0]), 6),
                alternateMax=round(float(np.max(scores[1:])), 6))


def edge_samples(data, start, length):
    # 参考信号每 8 帧变化一次。取两侧各半个台阶，保留原值，不能据此判断相位。
    if start < 4 or length < 0 or start + length + 4 > len(data):
        raise ValueError('Incomplete edge samples')
    return data[start-4:start+length+4].T.tolist()


def unshifted_copy(trace, block):
    # 用另一遍的整段偏移和此前所有位移定位，不在目标邻域搜索。
    offset = trace['initialOffset']
    for change in trace['changes']:
        if change['block'] == block:
            return None
        if change['block'] < block:
            offset += change['delta']
    return offset + block


def negative_windows(data, template):
    # 对阴性录音穷举连续八帧及全部相位。只检查最大误差，覆盖正式判据的超集。
    values = data.astype(float)
    count = len(data) - 7
    hits = np.zeros(count, dtype=bool)
    for phase in range(8):
        possible = np.ones(count, dtype=bool)
        for k in range(8):
            possible &= np.all(np.abs(values[k:k+count] - template[(phase+k) % 8]) <= 1, axis=1)
            if not possible.any():
                break
        hits |= possible
    return dict(windows=count, withinTolerance=int(hits.sum()))


def read(root, path):
    previous = json.loads(path.read_text())
    name = path.stem.removesuffix('-single').removesuffix('-split')
    capture, = root.glob('android-*/' + name + '.s16le.gz')
    raw = np.frombuffer(gzip.decompress(capture.read_bytes()), '<i2').reshape(-1, 2)
    mode = {None: None, 'single': 0, 'split': 1}[previous.get('playback')]
    current = diagnose(raw, previous['period'], mode)
    if json.loads(json.dumps(current)) != previous:
        raise ValueError(f'Archive mismatch: {path.name}')
    return current, raw


def analyze(root):
    directory = root / 'android-virtio'
    control = directory / 'p768-n4.json'
    report, samples = read(root, control)
    training = [samples[item['start']:item['start']+item['frames']] for item in report['candidates']]
    template = learn(training)
    result = dict(control=control.stem, controlCount=len(training), template=template.tolist(),
                  unresolved=[], shifts=[])
    copies = {}
    for path in sorted(directory.glob('*.json')):
        if path == control:
            continue
        report, raw = read(root, path)
        if path.stem == 'native24sequence-single':
            result['negativeApi24'] = negative_windows(raw, template)
        if 'unresolved' in report:
            result['unresolved'].append(path.stem)
            continue
        if 'playback' in report:
            copies[path.stem] = (report['channels'][0]['trace'], raw)
        for item in report['candidates'] + report.get('otherShifts', []):
            start, n = item['start'], item['frames']
            gap = raw[start:start+n]
            check = compare(gap, template)
            row = dict(source=path.stem, block=item['block'], frames=n, start=start,
                       spectral=(item['signature'] or {}).get('matched'), comparison=check)
            row['stereoPhase'] = stereo_phase(gap, template)
            if 'halves' in item:
                row['halves'] = [compare(gap[:n//2], template), compare(gap[n//2:], template)]
            result['shifts'].append(row)
    for row in result['shifts']:
        if row['comparison'] is not None or row['source'] not in copies:
            continue
        source, mode = row['source'].rsplit('-', 1)
        other = 'single' if mode == 'split' else 'split'
        row['controls'] = {}
        if row['frames'] < 8:
            row['edgeSamples'] = edge_samples(copies[row['source']][1], row['start'], row['frames'])
        for key in (source + '-' + other, 'native24sequence-' + mode):
            trace, data = copies[key]
            start = unshifted_copy(trace, row['block'])
            if start is not None:
                if not 0 <= start <= len(data) - row['frames']:
                    raise ValueError('Control outside recording')
                samples = data[start:start+row['frames']]
                row['controls'][key] = dict(start=start, **stereo_phase(samples, template))
                if row['frames'] < 8:
                    row['controls'][key]['edgeSamples'] = edge_samples(data, start, 0)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path, help='Archive containing android-virtio and raw captures')
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
