"""Generate independent coded signals or compare with FFmpeg or separately decoded native PCM."""
import argparse
import base64
import json
from pathlib import Path
import subprocess

import numpy as np


PAIRS = [('mp3', 'mp3'), ('adts', 'adts'), ('ogg', 'ogg'), ('mp3', 'adts')]
ENCODERS = {'mp3': 'libmp3lame', 'adts': 'aac', 'ogg': 'libopus'}


def ffmpeg(data, *args):
    return subprocess.check_output(['ffmpeg', '-v', 'error', *args, 'pipe:1'], input=data)


def fixtures():
    rng = np.random.default_rng(11999)
    files = []
    for pair in PAIRS:
        for kind in pair:
            samples = np.repeat(rng.integers(-4000, 4000, 1536), 8).astype('<i2')
            options = ['-write_xing', '0', '-id3v2_version', '0'] if kind == 'mp3' else []
            audio = ffmpeg(samples.tobytes(), '-f', 's16le', '-ar', '48000', '-ac', '1',
                           '-i', 'pipe:0', '-c:a', ENCODERS[kind], '-b:a', '96k', *options, '-f', kind)
            files.append(dict(kind=kind, audio=base64.b64encode(audio).decode()))
    return files


def decode(item):
    data = ffmpeg(base64.b64decode(item['audio']), '-i', 'pipe:0', '-f', 's16le')
    return np.frombuffer(data, '<i2').astype(float)


def match(signal, template):
    from android_wave import correlation
    scores = correlation(signal, template)
    index = int(scores.argmax())
    return index, round(float(scores[index]), 6)


def compare(signal, references):
    rows = []
    previous_end = 0
    for first, second in references:
        a, b = match(signal, first), match(signal, second)
        left, right = match(signal, first[-6000:]), match(signal, second[:6000])
        ok = (a[0] >= previous_end and a[0] + len(first) == b[0] == left[0] + 6000 == right[0]
              and min(m[1] for m in (a, b, left, right)) >= .95)
        rows.append(dict(first=a, second=b, left=left, right=right, passed=ok))
        previous_end = b[0] + len(second)
    return rows


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('defines', type=Path)
    parser.add_argument('--capture', type=Path)
    parser.add_argument('--native', type=Path, help='Directory of isolated native PCM files')
    args = parser.parse_args()
    if args.native and not args.capture:
        parser.error('--native requires --capture')
    if args.capture is None:
        with args.defines.open('x') as out:
            json.dump({'WAVE_FILES': json.dumps(fixtures(), separators=(',', ':'))}, out)
    else:
        files = json.loads(json.loads(args.defines.read_text())['WAVE_FILES'])
        if [f['kind'] for f in files] != [kind for pair in PAIRS for kind in pair]:
            raise ValueError('Invalid fixture order')
        pcm = list(map(decode, files))
        alignment = []
        if args.native:
            for i, ff in enumerate(pcm):
                native = np.fromfile(args.native / f'wave-{i}.s16le', '<i2').astype(float)
                if len(native) != len(ff):
                    raise ValueError(f'Unexpected frame count in reference {i}')
                # 仅报告中段相对位置，拼接比较仍使用完整、未经移动的原生参考。
                pos, score = match(ff, native[2000:-2000])
                if score < .95:
                    raise ValueError(f'Native reference {i} does not match the input')
                lag = pos - 2000
                zeros = len(native) - np.flatnonzero(native)[-1] - 1
                alignment.append(dict(ffmpegOffsetFrames=lag, score=score, trailingZeros=int(zeros)))
                pcm[i] = native
        reference = list(zip(pcm[::2], pcm[1::2]))
        data = np.fromfile(args.capture, '<i2').reshape(-1, 2).astype(float)
        channels = [compare(signal, reference) for signal in data.T]
        report = dict(pairs=PAIRS, frames=list(map(len, pcm)), channels=channels)
        if args.native:
            report['nativeAlignment'] = alignment
        print(json.dumps(report, indent=2))
        if not all(row['passed'] for channel in channels for row in channel):
            raise SystemExit(1)
