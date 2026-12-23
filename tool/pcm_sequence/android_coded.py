"""Replay API 33 compressed pairs without adjusting either PCM or acceptance."""
import argparse
import gzip
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import numpy as np

from android_packets import PERIOD, packet_index
from decoded_wave import PAIRS, match
from virtio_fill import signature


def periods(data, reference):
    # 每对文件从共享输出第零帧分段。低相关或左右定位不一致时断开轨迹。
    changes, uncertain = [], []
    previous = None
    for block in range(0, len(reference)-PERIOD+1, PERIOD):
        left = block+32
        sample = reference[left:block+PERIOD-32]
        hits = [match(channel, sample) for channel in data.T]
        if hits[0][0] != hits[1][0] or min(score for _, score in hits) < .95:
            uncertain.append(dict(block=block, hits=hits))
            previous = None
            continue
        offset = hits[0][0]-left
        if previous is not None and offset != previous:
            gap = data[block+previous:block+offset]
            changes.append(dict(block=block, delta=offset-previous,
                                signature=signature(gap) if offset > previous else None))
        previous = offset
    return dict(fullPeriods=len(reference)//PERIOD, uncertain=uncertain, changes=changes)


def verify(directory, name, script, *args):
    tool = Path(__file__).with_name(script)
    trial = subprocess.run([sys.executable, '-B', tool, *args], stdout=subprocess.PIPE)
    expected = int((directory/f'{name}.exit').read_text())
    if trial.returncode != expected or trial.stdout != (directory/f'{name}.json').read_bytes():
        raise ValueError(f'Replay mismatch: {directory.name}/{name}')


def replay(root):
    old = root.parent.parent/'2026-12-21/android-calibration'
    refs = []
    differences = []
    for i in range(2*len(PAIRS)):
        name = f'references/wave-{i}.s16le'
        current = np.fromfile(root/name, '<i2').astype(float)
        prior = np.fromfile(old/name, '<i2').astype(float)
        if len(current) != len(prior):
            raise ValueError(f'Reference length changed: {name}')
        differences.append(int(np.max(np.abs(prior-current))))
        refs.append(current)
    result = dict(maxErrorVsApi24=differences)
    with tempfile.TemporaryDirectory() as tmp:
        for mode in ('timer50', 'default'):
            directory = root/mode
            for trial in ('direct', 'coded'):
                raw = gzip.decompress((directory/f'{trial}.s16le.gz').read_bytes())
                data = np.frombuffer(raw, '<i2').reshape(-1, 2)
                packet_index((directory/f'{trial}.txt').read_text().splitlines(), len(data))
                path = Path(tmp)/'audio.raw'
                path.write_bytes(raw)
                if trial == 'direct':
                    verify(directory, 'direct', 'android_wave.py', path, '--control')
                    continue
                args = ('decoded_wave.py', old/'decoded.json', '--capture', path)
                verify(directory, 'ffmpeg', *args)
                verify(directory, 'native', *args, '--native', root/'references')
                stereo = data.astype(float)
                result[mode] = [periods(stereo, np.concatenate(refs[i:i+2]))
                                for i in range(0, len(refs), 2)]
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(replay(parser.parse_args().root), indent=2))
