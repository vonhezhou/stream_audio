"""Compare single vs split playback in raw stereo emulator PCM, without resampling."""
import argparse
import json

import numpy as np
from scipy.signal import correlate, find_peaks


def reference():
    seed = 123
    samples = []
    for _ in range(3000):
        seed = (1664525 * seed + 1013904223) & 0xffffffff
        samples.append((seed >> 19) - 4096)
    return np.repeat(samples, 8).astype(float)


def correlation(signal, template):
    if len(signal) < len(template) or not np.any(template):
        raise ValueError('Incomplete output or silent reference')
    energy = np.cumsum(np.r_[0., signal ** 2])
    norm = np.sqrt(energy[len(template):] - energy[:-len(template)])
    return correlate(signal, template, mode='valid') / (np.maximum(norm, 1.) * np.linalg.norm(template))


def locate(signal, expected, start, end):
    scores = correlation(signal, expected[start:end])
    # 回采可能从首个样本开始，或恰好在末样本结束。只扩展分数，不补录音。
    peaks = find_peaks(np.r_[-np.inf, scores, -np.inf], distance=21000)[0] - 1
    if len(peaks) < 2:
        raise ValueError('Expected two distinct playbacks')
    hits = sorted(peaks[np.argsort(scores[peaks])[-2:]])
    return [(int(p - start), round(float(scores[p]), 6)) for p in hits]


def measure(signal, split=11999):
    expected = reference()
    if signal.size < 48000:
        raise ValueError('Incomplete capture')
    windows = {}
    for width in (6000, 240):
        before = locate(signal, expected, split - width, split)
        after = locate(signal, expected, split, split + width)
        windows[width] = dict(before=before, after=after,
                              shift=[b[0]-a[0] for a, b in zip(before, after)])
    return windows


def join_silence(signal, baseline, split, windows):
    # 只解释宽窄窗一致、两侧内容逐样本相同的静音插入，不修正验收结果。
    gaps = []
    for index in (0, 1):
        offsets = set()
        for window in windows.values():
            before, after = (window[key][index] for key in ('before', 'after'))
            if min(before[1], after[1]) < .95:
                break
            offsets.add((before[0], after[0]))
        else:
            if len(offsets) != 1:
                continue
            left, right = offsets.pop()
            if (0 <= left < right and right + len(baseline) <= len(signal)
                    and np.array_equal(signal[left:left+split], baseline[:split])
                    and not np.any(signal[left+split:right+split])
                    and np.array_equal(signal[right+split:right+len(baseline)], baseline[split:])):
                gaps.append(dict(playback=index+1, frame=split, silence=right-left))
    return gaps


def third_pcm(signal, control=None):
    # 单独定位 12 ms 的中段，避免两次方向相反的位移被整段相关抵消。
    source = reference()
    whole = locate(signal, source, 0, len(source))
    middle = locate(signal, source, 11999, 12575)
    joins = {split: measure(signal, split) for split in (11999, 12575)}
    positions = [middle] + [w[side] for windows in joins.values()
                            for w in windows.values() for side in ('before', 'after')]
    passed = all(score >= .95 and origin == whole[i][0]
                 for pair in [whole] + positions for i, (origin, score) in enumerate(pair))
    result = dict(whole=whole, middle=middle, joins=joins, passed=passed)
    if control is not None:
        calibration = calibrate(control)
        start = calibration['first'][0]
        other = calibration['second'][0]
        baseline = control[start:start+24000]
        if not calibration['passed'] or not np.array_equal(baseline, control[other:other+24000]):
            raise ValueError('Control playbacks must match exactly at calibrated spacing')
        differences = [int(np.count_nonzero(signal[i:i+24000] != baseline)) for i, _ in whole]
        first, second = (hit[0] for hit in whole)
        # 撤销的音频也不能在参考信号之前、之间或之后单独出现。
        outside = sum(int(np.count_nonzero(block)) for block in
                      (signal[:first], signal[first+24000:second], signal[second+24000:]))
        if not passed:
            result['exactJoinSilence'] = [gap for split, windows in joins.items()
                                          for gap in join_silence(signal, baseline, split, windows)]
        result.update(differences=differences, outside=outside,
                      passed=passed and not any(differences) and outside == 0)
    return result


def calibrate(signal):
    # 原生对照包含 4800 帧前导、段间和尾部静音。先验证整段匹配和固定间距。
    first, second = locate(signal, reference(), 0, 24000)
    return dict(first=first, second=second, spacing=second[0]-first[0],
                passed=bool(second[0]-first[0] == 28800 and min(first[1], second[1]) >= .95))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('file')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--third', action='store_true', help='Check the 576-frame middle PCM request')
    mode.add_argument('--control', action='store_true', help='Require the single-write control spacing')
    parser.add_argument('--baseline', help='Require exact samples from a calibrated single write')
    args = parser.parse_args()
    if args.baseline and not args.third:
        parser.error('--baseline requires --third')
    data = np.fromfile(args.file, '<i2').reshape(-1, 2).astype(float)
    if args.third:
        controls = (np.fromfile(args.baseline, '<i2').reshape(-1, 2).astype(float).T
                    if args.baseline else [None, None])
        checks = [third_pcm(channel, control) for channel, control in zip(data.T, controls)]
        print(json.dumps(checks, indent=2))
        aligned = [p[0] for p in checks[0]['whole']] == [p[0] for p in checks[1]['whole']]
        raise SystemExit(0 if aligned and all(c['passed'] for c in checks) else 1)
    results = [measure(channel) for channel in data.T]
    if args.control:
        checks = [calibrate(channel) for channel in data.T]
        print(json.dumps(dict(calibration=checks, windows=results), indent=2))
        if not all(check['passed'] for check in checks):
            raise SystemExit(1)
    else:
        print(json.dumps(results, indent=2))
    # 小窗口只用于定位，不能替代宽窗口的验收。
    for result in results:
        for window in result.values():
            if any(window['shift']) or min(s for _, s in window['before'] + window['after']) < .95:
                raise SystemExit(1)
