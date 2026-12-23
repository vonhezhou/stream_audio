"""Check a fixed earlier packet boundary against archived 48 kHz VirtIO captures."""
import argparse
from collections import Counter
import gzip
import json
from pathlib import Path

import numpy as np

from android_alsa import bracket, parse
from android_clock import causal, offset, relative
from android_edges import inspect
from android_packet_position import direct_rows
from android_plateaus import calibration, recordings
from android_packets import PERIOD, UNIT, packet_index
from virtio_fill import diagnose


# 从 android-timer 的包末距离众数得到，不能按目标录音移动或增大容差。
ENDS = (1180, 1181)


def candidates(edges, start):
    # 只用位移之前的回采帧号，保留每个可能的包末和正余量。满 66 帧另计。
    if not edges or not 0 <= start < edges[-1]:
        raise ValueError('Boundary outside capture')
    options = {}
    for i, edge in enumerate(edges):
        values = [edge+end-start for end in ENDS if 0 < edge+end-start < UNIT]
        if values:
            options[i] = values
    return options


def evaluate(edges, rows):
    counts, cases = Counter(), []
    for block, end, high, delta in rows:
        if end != high or delta < 0 or end >= edges[-1]:
            raise ValueError('Invalid displacement')
        options = candidates(edges, end-delta)
        kind = 'steady' if not delta else 'partial' if delta % UNIT else 'full'
        counts[kind] += 1
        if options:
            counts[kind+'Candidate'] += 1
        if len(options) > 1:
            counts[kind+'Multiple'] += 1
        if options or kind == 'partial':
            matched = [i for i, values in options.items() if delta % UNIT in values]
            if matched:
                counts['matched'] += 1
            cases.append(dict(kind=kind, block=block, start=end-delta, delta=delta,
                              candidates=options, matched=matched))
    return counts, cases


def recording(base):
    raw = np.frombuffer(gzip.decompress(base.with_suffix('.s16le.gz').read_bytes()), '<i2').reshape(-1, 2)
    lines = base.with_suffix('.txt').read_text().splitlines()
    edges, _ = packet_index(lines, len(raw))
    report = diagnose(raw, PERIOD)
    if 'unresolved' in report:
        raise ValueError(f'Unresolved trace: {base}')
    rows = direct_rows(report)
    if len(rows) != 42:
        raise ValueError('Incomplete trace')
    counts, cases = evaluate(edges, rows)
    if base.parent.name == 'android-clock':
        _, samples = parse(base.with_suffix('.status'))
        pings = [tuple(map(int, line.split())) for line in base.with_suffix('.clock').read_text().splitlines()]
        limits = offset(pings, samples[0][0], samples[-1][1])
        for case in cases:
            if len(case['candidates']) != 1:
                continue
            packet, = case['candidates']
            stamp = int(lines[packet].split()[0])
            windows = [bracket(samples, case['block'] + k*PERIOD) for k in (0, 1)]
            case.update(causalUs=[causal(stamp, w, pings) for w in windows],
                        offsetModelUs=[relative(stamp, w, limits) for w in windows])
            for model, label in [('causalUs', 'Causal'), ('offsetModelUs', 'Offset')]:
                first, following = case[model]
                if first[0] > 0 and following[1] < 0:
                    counts[case['kind']+'Between'+label] += 1
                if first[1] < 0 or following[0] > 0:
                    counts[case['kind']+'Outside'+label] += 1
    return counts, cases


def classify_range(edges, block, low, high, delta):
    if low > high or delta is None:
        raise ValueError('Unresolved shift')
    # 不能从多个可行起点中挑选命中者，逐一核对分类。
    counts, _ = evaluate(edges, [(block, low, low, delta)])
    for pos in range(low+1, high+1):
        other, _ = evaluate(edges, [(block, pos, pos, delta)])
        if other != counts:
            return Counter(ambiguous=1)
    return counts


def playback(root):
    values = calibration(root)
    totals = Counter()
    details = {}
    for path, raw, copies in recordings(root, values):
        edges, _ = packet_index((path/'packets.txt').read_text().splitlines(), len(raw))
        for name, groups in copies:
            groups = list(groups)
            shifts = {g['block']: g['nearest'] for g in inspect(raw, values, groups)['gaps']}
            counts, cases = Counter(), []
            for i, (low, high) in enumerate(groups[1:], 1):
                block = i*PERIOD
                delta = shifts.get(block, 0)
                outcome = classify_range(edges, block, low, high, delta)
                counts.update(outcome)
                if outcome['ambiguous'] or delta % UNIT:
                    cases.append(dict(block=block, low=low, high=high, delta=delta,
                                      matched=None if outcome['ambiguous'] else bool(outcome['matched'])))
            totals.update(counts)
            details[str(path.relative_to(root)/name)] = dict(counts=counts, cases=cases)
    return dict(counts=totals, recordings=details)


def analyze(root):
    results = {}
    for group, folder, prefixes in [
        ('timer', 'android-timer', ('t100', 't100b', 't200', 't50')),
        ('clock', 'android-clock', ('normal', 'hz50', 'hz200')),
        ('tinyplay', 'android-modes', ('silent', 'back')),
        ('alsa', 'android-alsa', ('alsa-silent',)),
    ]:
        totals, details = Counter(), {}
        for prefix in prefixes:
            first = 2 if prefix == 't100' else 1
            for i in range(first, first+4):
                name = f'{prefix}-{i}'
                counts, cases = recording(root/folder/name)
                totals.update(counts)
                details[name] = dict(counts=counts, cases=cases)
        results[group] = dict(counts=totals, recordings=details)
    results['playback'] = playback(root.parent/'2026-12-21')
    return results


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
