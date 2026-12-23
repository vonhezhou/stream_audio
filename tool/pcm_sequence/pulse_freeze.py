"""Compare PulseAudio freeze cursors with a nonzero frame-numbered mono signal."""
import json
from pathlib import Path
import re
import sys

import numpy as np


def analyze(samples, log, rounds=None):
    markers = re.findall(r'PULSE_FREEZE withdraw=(true|false) positionUs=(\d+) frozen=(null|\d+)', log)
    if not markers or len(markers) % 2 or samples.ndim != 2 or samples.shape[1] != 2:
        raise ValueError('Missing pause/withdraw pairs or stereo samples')
    devices = re.findall(r'PULSE_DEVICE round=(\d+) withdraw=(true|false) '
                         r'returnedBytes=(\d+) prefixBytes=(\d+) drainedBytes=(\d+)', log)
    # 旧存档没有设备计数。新采集必须逐轮完整，不能把缺失记录视为零误差。
    if rounds is not None and len(markers) != 2 * rounds:
        raise ValueError('Incomplete freeze rounds')
    if (rounds is not None or 'PULSE_DEVICE' in log) and len(devices) != len(markers):
        raise ValueError('Incomplete device observations')
    rows = []
    for channel, signal in enumerate(samples.T):
        nonzero = np.flatnonzero(signal)
        runs = np.split(nonzero, np.flatnonzero(np.diff(nonzero) > 1) + 1)
        if len(runs) != 2 * len(markers):
            raise ValueError(f'Expected {2 * len(markers)} non-silent runs, found {len(runs)}')
        for i, (withdraw, position, frozen) in enumerate(markers):
            cursor = int(frozen) if frozen != 'null' else None
            if (withdraw == 'true') != bool(i % 2) or (cursor is not None) != bool(i % 2):
                raise ValueError('Unexpected control order')
            before, after = runs[2*i:2*i+2]
            a, b = signal[before].astype(int), signal[after].astype(int)
            last, first = int(a[-1]), int(b[0])
            delta = first - last - 1
            clean = bool(np.all(np.diff(a) == 1) and np.all(np.diff(b) == 1))
            passed = (clean and int(a[0]) == 1 and int(b[-1]) == 24000 and delta == 0
                      and (cursor is None or cursor == last))
            rows.append(dict(channel=channel, round=i//2, positionUs=int(position), frozen=cursor,
                             start=int(a[0]), before=last, after=first, end=int(b[-1]),
                             gapFrames=delta, contiguousRuns=clean, passed=passed))
            if devices:
                index, action, returned, prefix, drained = devices[i]
                if int(index) != i//2 or action != withdraw:
                    raise ValueError('Device observation out of order')
                returned, prefix, drained = map(int, (returned, prefix, drained))
                consumed = returned + prefix
                expected = 48000 if cursor is None else 2 * cursor
                valid = (returned % 2 == 0 and prefix % 2 == 0 and consumed == expected
                         and consumed + drained == 48000
                         and (cursor is not None or prefix == 0))
                rows[-1].update(monitorPassed=passed,
                                device=dict(returnedBytes=returned, prefixBytes=prefix,
                                            drainedBytes=drained, passed=valid),
                                passed=passed and valid)
    return rows


def analyze_three(samples, log, rounds, *, rewinds=None):
    markers = re.findall(r'PULSE_THREE round=(\d+) removed=(\d+) frozen=(\d+) '
                         r'returnedBytes=(\d+) prefixBytes=(\d+) drainedBytes=(\d+)', log)
    if (not rounds or rounds < 1 or len(markers) != rounds * 3
            or samples.ndim != 2 or samples.shape[1] != 2):
        raise ValueError('Expected one stereo capture for each withdrawal')
    if rewinds is not None and len(rewinds) != 3 * len(markers):
        raise ValueError('Wave and rewind counts differ')
    ends = [0, 12000, 19200, 24000]
    source = np.arange(1, 24001)
    rows = []
    for channel, signal in enumerate(samples.T):
        nonzero = np.flatnonzero(signal)
        runs = np.split(nonzero, np.flatnonzero(np.diff(nonzero) > 1) + 1)
        if len(runs) != 2 * len(markers):
            raise ValueError(f'Unexpected number of non-silent runs: {len(runs)}')
        for i, marker in enumerate(markers):
            trial, removed, frozen, returned, prefix, drained = map(int, marker)
            if (trial, removed) != divmod(i, 3) or not 0 < frozen < ends[1]:
                raise ValueError('Invalid withdrawal order or cursor')
            before, after = [signal[r] for r in runs[2*i:2*i+2]]
            expected = np.r_[source[frozen:ends[removed]], source[ends[removed+1]:]]
            device = (not (returned % 2 or prefix % 2) and returned + prefix == frozen * 2
                      and drained == expected.size * 2)
            monitor = np.array_equal(before, source[:frozen]) and np.array_equal(after, expected)
            rows.append(dict(channel=channel, round=trial, removed=removed, frozen=frozen,
                             returnedBytes=returned, prefixBytes=prefix, drainedBytes=drained,
                             beforeFrames=before.size, afterFrames=after.size,
                             monitorPassed=monitor, devicePassed=device, passed=monitor and device))
            if rewinds is not None:
                # 完全由服务端三次回执预测监听内容，不搜索或移动录音起点。
                start, pause, resume = rewinds[3*i:3*i+3]
                if (min(start, pause, resume) < 0 or start >= frozen or
                        frozen + pause > ends[1] or resume >= expected.size):
                    raise ValueError('Rewind outside the tested playback window')
                matches = (np.array_equal(before, source[start:frozen+pause]) and
                           np.array_equal(after, expected[resume:]))
                rows[-1].update(startFrames=start, pauseFrames=pause, resumeFrames=resume,
                                rewindMatches=matches)
    return rows


if __name__ == '__main__':
    out = Path(sys.argv[1])
    raw = np.fromfile(out / 'freeze.s16le', '<i2').reshape(-1, 2)
    count = out / 'rounds.txt'
    logs = [out/name for name in ('flutter.log', 'native.log') if (out/name).is_file()]
    if len(logs) != 1:
        raise ValueError('Expected exactly one playback log')
    analyzer = analyze_three if (out / 'three.txt').exists() else analyze
    report = analyzer(raw, logs[0].read_text(), int(count.read_text()) if count.exists() else None)
    (out / 'freeze.json').write_text(json.dumps(report, indent=2) + '\n')
    sys.exit(0 if all(row['passed'] for row in report) else 1)
