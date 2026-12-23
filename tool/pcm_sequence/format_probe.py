"""Exercise actual Apple decode-only output across isolated and concatenated inputs."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / 'build/validation/pcm_sequence'


def fixture(work, kind, rate, channels, hz, xing=False):
    path = work / f'{kind}-{rate}-{channels}-{hz}-{xing}'
    options = (['-c:a', 'libmp3lame', '-write_xing', str(int(xing)), '-id3v2_version', '0']
               if kind == 'mp3' else ['-c:a', 'aac', '-profile:a', 'aac_low'])
    signal = f'0.1*sin(2*PI*{hz}*t)'
    if channels == 2:
        signal += '|0.1*sin(2*PI*1320*t)'
    subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i',
                    f'aevalsrc={signal}:s={rate}:d=0.3',
                    '-ac', str(channels), *options, '-b:a', '64k', '-f', kind, path], check=True)
    return path.read_bytes()


def decode(probe, work, kind, data, chunk):
    source, output = work/'input', work/'output'
    source.write_bytes(data)
    row = json.loads(subprocess.check_output([*probe, kind, source, str(chunk), output]))
    pcm = output.read_bytes()
    assert len(pcm) == row['frames'] * row['channels'] * 2
    row['pcmSha256'] = hashlib.sha256(pcm).hexdigest()
    return row, pcm


def tones(pcm, row):
    # 固定取尾部之前 200–100 ms。单段和正常交付两段时均避开首尾填充。
    n = row['rate'] // 10
    if not n or row['frames'] < 2*n:
        return []
    samples = np.frombuffer(pcm, '<i2').reshape(-1, row['channels'])[-2*n:-n]
    bins = np.abs(np.fft.rfft(samples, axis=0)) * 2 / n
    return np.round(bins[[44, 88, 132]].T, 2).tolist()


def matrix(probe, work, kind):
    files = {'head': (24000, 1, 440), 'same': (24000, 1, 880),
             'rate': (22050, 1, 880), 'version': (48000, 1, 880),
             'channels': (24000, 2, 880), 'both': (48000, 2, 880)}
    if kind == 'mp3':
        files['xing'] = (24000, 1, 880, True)
    inputs, controls, rows = {}, {}, {}
    for name, spec in files.items():
        data = inputs[name] = fixture(work, kind, *spec)
        row, pcm = decode(probe, work, kind, data, 8192)
        assert pcm and row['state'] == 'completed' and (row['rate'], row['channels']) == spec[:2]
        controls[name] = pcm
        rows[name] = dict(row, tones=tones(pcm, row), bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
    invalid, empty = decode(probe, work, kind, bytes(1024), 225)
    assert not empty and invalid['state'] == 'failed' and invalid['code'] == 'malformedInput'
    pairs = {}
    for name in list(files)[1:]:
        for a, b in [('head', name), (name, 'head')]:
            trials = {}
            for chunk in (8192, 225, 1):
                row, pcm = decode(probe, work, kind, inputs[a]+inputs[b], chunk)
                trials[chunk] = dict(row, tones=tones(pcm, row), firstOnly=pcm == controls[a],
                                     sameAsSeparate=pcm == controls[a]+controls[b])
            assert all(v == trials[8192] for v in trials.values()), (kind, a, b, trials)
            pairs[a+'+'+b] = dict(chunks=list(trials), **trials[8192])
    return dict(controls=rows, invalid=invalid, pairs=pairs)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--simulator', help='Booted iOS simulator UDID')
    sim = parser.parse_args().simulator
    command = ['xcrun', 'simctl', 'spawn', sim, BIN/'ios/format-probe'] if sim else [BIN/'format-probe']
    with tempfile.TemporaryDirectory() as folder:
        print(json.dumps({kind: matrix(command, Path(folder), kind) for kind in ('mp3', 'adts')}, indent=2, sort_keys=True))
