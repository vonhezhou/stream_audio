"""Diagnose 48 kHz stereo VirtIO fill in the two-copy control, without fixing gaps."""
import argparse
import gzip
import json
from pathlib import Path
import wave

import numpy as np

from android_wave import calibrate, measure, reference
from period_trace import trace


def control():
    # 保持两段及原始间隔不变，额外尾静音只用于防止 tinyplay 在测试信号内关流。
    silence = np.zeros(4800)
    pcm = np.r_[silence, reference(), silence, reference(), silence, np.zeros(22080)]
    return np.repeat(pcm.astype('<i2')[:, None], 2, axis=1)


def signature(gap):
    return _spectrum(gap, 32)


def _spectrum(gap, minimum):
    # 两端排除重采样过渡，取完整的 8 帧周期。输入须为原始双声道，不能归一化。
    core = gap[4:-4]
    core = core[:len(core) // 8 * 8].astype(float)
    if len(core) < minimum:
        return None
    phase = np.arange(len(core)) * np.pi / 4
    coeff = 2 * (np.exp(-1j * phase) @ core) / len(core)
    amplitude = np.abs(coeff)
    delta = float(np.angle(coeff[1] * coeff[0].conjugate()))
    peak = float(np.max(np.abs(core)))
    matched = (peak == 2 and np.all((amplitude >= 1.7) & (amplitude <= 2.4))
               and abs(delta - np.pi / 4) <= .16)
    return dict(peak=peak, amplitudes=amplitude.round(4).tolist(),
                phaseRad=round(delta, 4), matched=bool(matched))


def other_shift(gap, unit):
    # 短样本不足四周期时仅展示频谱，不给出是否命中的判断。
    result = dict(signature=signature(gap))
    if result['signature'] is None:
        spectrum = _spectrum(gap, 16)
        if spectrum:
            del spectrum['matched']
            result['shortSpectrum'] = spectrum
    # 仅按设备已知填充量拆分，不搜索最优切点。
    if len(gap) == 2 * unit:
        result['halves'] = [signature(gap[:unit]), signature(gap[unit:])]
    return result


def diagnose(data, period, playback=None, *, split_first=False):
    if data.ndim != 2 or data.shape[1] != 2 or len(data) < 48000:
        raise ValueError('Expected the two-copy stereo control')
    if split_first and playback is None:
        raise ValueError('Reverse order requires two independent playbacks')
    index = 1 - playback if split_first else playback
    report = dict(period=period, frames=len(data), channels=[])
    if split_first:
        report['splitFirst'] = True
        report['copyIndex'] = index
    if playback is not None:
        report['playback'] = ('single', 'split')[playback]
    for signal in data.astype(float).T:
        row = {}
        report['channels'].append(row)
        try:
            if playback is None:
                row['calibration'] = calibrate(signal)
            row['windows'] = measure(signal)
        except ValueError as error:
            row['calibrationError'] = str(error)
        try:
            row['trace'] = trace(signal, period, index)
        except ValueError as error:
            row['traceError'] = str(error)
    left, right = [row.get('trace') for row in report['channels']]
    if not left or not right or left['initialOffset'] != right['initialOffset'] or left['changes'] != right['changes']:
        report['unresolved'] = 'Missing or inconsistent stereo alignment'
        return report
    offset = left['initialOffset']
    gaps, other = [], []
    for change in left['changes']:
        block = change['block']
        delta = change['delta']
        # 只检查相邻、同一段信号内的整块位移，不跨中间静音猜测插入位置。
        if (delta > 0 and block - change['previousBlock'] == period
                and (playback is not None or 4800 < block < 28800 or 33600 < block < 57600)):
            start = block + offset
            if 0 <= start and start + delta <= len(data):
                gap = data[start:start + delta]
                item = dict(block=block, start=start, frames=delta)
                if delta == period // 16:
                    gaps.append(dict(item, signature=signature(gap)))
                else:
                    other.append(dict(item, **other_shift(gap, period // 16)))
        offset += delta
    report['candidates'] = gaps
    if other:
        report['otherShifts'] = other
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--generate', type=Path, help='Write padded tinyplay WAV')
    parser.add_argument('--period', type=int)
    parser.add_argument('--split-first', action='store_true',
                        help='Split playback was first. Window arrays remain in recording order.')
    parser.add_argument('--playback', choices=['single', 'split'],
                        help='Analyze one of two separate plugin playbacks instead of direct control')
    parser.add_argument('capture', type=Path, nargs='?')
    args = parser.parse_args()
    if args.split_first and (args.playback is None or args.generate):
        parser.error('--split-first requires a plugin playback capture')
    if args.generate:
        if args.capture or args.period or args.playback:
            parser.error('Generate separately from analysis')
        with args.generate.open('xb') as dest, wave.open(dest, 'wb') as out:
            out.setparams((2, 2, 48000, 0, 'NONE', 'NONE'))
            out.writeframes(control().tobytes())
    else:
        if not args.capture or not args.period or not 640 <= args.period <= 4800:
            parser.error('Specify a stereo capture and period of 640 to 4800 frames')
        raw = args.capture.read_bytes()
        if args.capture.suffix == '.gz':
            raw = gzip.decompress(raw)
        playback = {None: None, 'single': 0, 'split': 1}[args.playback]
        result = diagnose(np.frombuffer(raw, '<i2').reshape(-1, 2), args.period, playback,
                          split_first=args.split_first)
        print(json.dumps(result, indent=2))
        if 'unresolved' in result:
            raise SystemExit(1)
