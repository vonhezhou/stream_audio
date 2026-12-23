"""Check fixed hypotheses from low-correlation captures, without realigning the audio."""
import argparse
import gzip
import json
from pathlib import Path

import numpy as np

from android_wave import locate, reference


def score(observed, expected):
    scale = np.linalg.norm(observed) * np.linalg.norm(expected)
    if not scale:
        raise ValueError('Silent comparison window')
    return round(float(observed @ expected / scale), 6)


def overlap(data, boundary, earlier, later):
    # 两侧的偏移将同一源边界投影到不同回采帧，禁止用得分调整重叠区间。
    start, end = boundary + later, boundary + earlier
    x = reference()
    width = end - start
    if (width <= 0
            or start < 68 or end + 68 > len(data) or data.shape[1:] != (2,)
            or boundary - width < 68 or boundary + width + 68 > len(x)):
        raise ValueError('Expected complete overlapping stereo windows')
    first, second = x[boundary-width:boundary], x[boundary:boundary+width]
    channels = []
    for signal in data.astype(float).T:
        middle = signal[start:end]
        channels.append(dict(
            before=score(signal[start-68:start-4], x[start-68-earlier:start-4-earlier]),
            after=score(signal[end+4:end+68], x[end+4-later:end+68-later]),
            earlierOnly=score(middle, first), laterOnly=score(middle, second),
            summed=score(middle, first + second)))
    return dict(boundary=boundary, earlierOffset=earlier, laterOffset=later,
                start=start, frames=width, channels=channels)


def cross_check(data, boundary, earlier, later):
    report = overlap(data, boundary, earlier, later)
    width = report['frames']
    x = reference()
    offsets = []
    for signal, row in zip(data.astype(float).T, report['channels']):
        # 第二遍独立定位边界两侧，允许第二遍本身在同一块之间存在间隔。
        a, left = locate(signal, x, boundary-width-68, boundary-4)[1]
        b, right = locate(signal, x, boundary+4, boundary+width+68)[1]
        if min(left, right) < .95 or min(a, b) - max(earlier, later) < 21000:
            raise ValueError('Unreliable second playback')
        offsets.append((a, b))
        first = signal[a+boundary-width:a+boundary]
        second = signal[b+boundary:b+boundary+width]
        target = signal[later+boundary:earlier+boundary]
        row['secondCopy'] = dict(
            offsets=[a, b], anchors=[left, right],
            earlierOnly=score(target, first), laterOnly=score(target, second),
            summed=score(target, first+second),
            relativeError=round(float(np.linalg.norm(target-first-second) / np.linalg.norm(target)), 6))
    if offsets[0] != offsets[1]:
        raise ValueError('Inconsistent stereo offsets')
    return report


def tail(data, offset):
    x = reference()
    length = len(data) - offset
    if not 128 <= length < len(x) or offset < 0 or data.shape[1:] != (2,):
        raise ValueError('Expected an incomplete stereo tail with a usable anchor')
    return dict(offset=offset, missingFrames=len(x)-length, final128=[
        score(signal[-128:], x[length-128:length]) for signal in data.astype(float).T])


def analyze(root):
    def capture(name):
        path, = root.glob('android-*/' + name + '.s16le.gz')
        return np.frombuffer(gzip.decompress(path.read_bytes()), '<i2').reshape(-1, 2)

    # 从同一批异常录音的局部相关峰得到的事后假设，不是独立的通过判据。
    return {
        'checked-single': cross_check(capture('checked'), 2112, 1173, 990),
        'p960-n4': cross_check(capture('p960-n4'), 1920, 5171, 5160),
        'p1056-n12': cross_check(capture('p1056-n12'), 480, 5592, 5196),
        'tiny1056': tail(capture('tiny1056'), 34834),
    }


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
