"""Replay API 33 audio timer trials, keeping the unpaired capture separate."""
import argparse
import json
from pathlib import Path
from statistics import median

from android_alsa import paired
from android_modes import summarize


def cadence(path):
    # 包表的单调性和总长度由 summarize 核验。保留首尾包，与原始记录一致。
    rows = path.with_suffix('.txt').read_text().splitlines()
    times, sizes = zip(*(map(int, row.split()) for row in rows))
    return dict(packets=len(rows), medianFrames=median(sizes),
                medianIntervalUs=median(b-a for a, b in zip(times, times[1:])))


def analyze(root):
    first = root/'t100-1.json'
    result = dict(unpaired=dict(name=first.stem, **summarize(first),
                                cadence=cadence(first)))
    for mode in ('t100', 't200', 't50', 't100b'):
        runs = []
        start = 2 if mode == 't100' else 1
        for i in range(start, start+4):
            path = root/f'{mode}-{i}.json'
            runs.append(dict(name=path.stem, **paired(path), cadence=cadence(path)))
        resolved = [r for r in runs if 'shifts' in r]
        shifts = [s for r in resolved for s in r['shifts']]
        result[mode] = dict(passed=sum(r['passed'] for r in runs),
                            minBound=min(r['minBound'] for r in runs),
                            resolved=len(resolved), shifts=len(shifts),
                            frames=sum(s['frames'] for s in shifts), runs=runs)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
