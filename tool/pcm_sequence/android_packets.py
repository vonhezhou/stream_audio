"""Check API 33 playback shifts against the captured gRPC packet boundaries."""
import argparse
from bisect import bisect_left, bisect_right
import gzip
from itertools import accumulate
import json
from pathlib import Path

import numpy as np

from virtio_fill import diagnose, signature
from virtio_template import compare, learn, read, stereo_phase, unshifted_copy

PERIOD = 1056
UNIT = PERIOD // 16


def packet_index(lines, frames):
    packets = [tuple(map(int, line.split())) for line in lines]
    if not packets or any(len(row) != 2 or row[1] <= 0 for row in packets):
        raise ValueError('Invalid packet length')
    times, sizes = zip(*packets)
    if sum(sizes) != frames or any(b < a for a, b in zip(times, times[1:])):
        raise ValueError('Packet clock reversal or frame count mismatch')
    # 从包长独立识别开头连续的短包，不从已知波形起点倒推。
    count = next((i for i, n in enumerate(sizes) if abs(n - UNIT) > 1), len(sizes))
    if count == len(sizes):
        raise ValueError('No regular packet after startup')
    return list(accumulate(sizes)), dict(
        shortPackets=count, shortFrames=sum(sizes[:count]),
        firstRegularPacketUs=times[count] - times[0])


def classify(edges, start, length):
    end = start + length
    if length <= 0 or start < 0 or end > edges[-1]:
        raise ValueError('Invalid displacement interval')
    # 边界为后一包首帧下标。与区间两端重合和严格跨包分别计数。
    left, right = bisect_right(edges, start), bisect_left(edges, end)
    return dict(start=start, frames=length, inside=right-left,
                startsOnEdge=left > 0 and edges[left-1] == start,
                endsOnEdge=edges[right] == end,
                framesSincePreviousEdge=end-edges[right-1] if right else None)


def check_window(data, start, frames, template):
    if start < 0 or frames <= 0 or start + frames > len(data):
        raise ValueError('Window outside recording')
    gap = data[start:start+frames]
    result = dict(start=start, comparison=compare(gap, template),
                  spectrum=signature(gap), phase=stereo_phase(gap, template))
    if frames == 2 * UNIT:
        result['halves'] = [compare(part, template) for part in np.split(gap, 2)]
    return result


def compare_copies(data, shifts, traces, template):
    rows = []
    for shift in shifts:
        block, frames = shift['block'], shift['frames']
        other = 'single' if shift['playback'] == 'split' else 'split'
        # 另一遍同一源周期作阴性对照，不能以录音绝对位置或最近的回采包为基准。
        start = unshifted_copy(traces[other], block)
        if start is None:
            raise ValueError('Both copies shifted at the same source block')
        rows.append(dict(playback=shift['playback'], block=block, frames=frames,
                         observed=check_window(data, shift['start'], frames, template),
                         control=check_window(data, start, frames, template)))
    return rows


def analyze(directory, template=None, *, include_edges=False):
    data = np.frombuffer(gzip.decompress((directory/'capture.s16le.gz').read_bytes()),
                         '<i2').reshape(-1, 2)
    edges, prefix = packet_index((directory/'packets.txt').read_text().splitlines(), len(data))
    reverse = directory.name.endswith('reverse')
    order = ['split', 'single'] if reverse else ['single', 'split']
    n = prefix['shortPackets']
    shifts = []
    traces = {}
    for index, mode in enumerate(order):
        report = diagnose(data, PERIOD, int(mode == 'split'), split_first=reverse)
        if 'unresolved' in report or json.loads(json.dumps(report)) != json.loads((directory/(mode+'.json')).read_text()):
            raise ValueError(f'Cannot verify stereo alignment for {directory}/{mode}')
        trace = report['channels'][0]['trace']
        traces[mode] = trace
        offset = trace['initialOffset']
        if n * UNIT > 24000 or offset + n * UNIT > len(data):
            raise ValueError('Invalid playback control window')
        if index == 0:
            # 频谱窗口固定从第 0 帧开始，每 66 帧一段，不移动切点找最佳匹配。
            if n*UNIT > offset:
                raise ValueError('Prefix overlaps the first playback')
            prefix.update(firstSignal=offset, unconfirmed=[
                i for i in range(n) if not signature(data[i*UNIT:(i+1)*UNIT])['matched']])
        else:
            prefix['secondPlaybackMatches'] = [
                i for i in range(n)
                if signature(data[offset+i*UNIT:offset+(i+1)*UNIT])['matched']]
        changes = report['candidates'] + report.get('otherShifts', [])
        if len(changes) != len(trace['changes']):
            raise ValueError('Unclassified source displacement')
        for change in sorted(changes, key=lambda row: row['block']):
            item = classify(edges, change['start'], change['frames'])
            shifts.append(dict(playback=mode, block=change['block'], **item))
    if template is not None:
        pairs = compare_copies(data, shifts, traces, template)
        if include_edges:
            for pair, shift in zip(pairs, shifts):
                pair['packet'] = shift
        return pairs
    return dict(prefix=prefix, shifts=shifts)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path, help='Archive containing android-frame and android-order')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--standby-controls', action='store_true',
                      help='Compare standby and adjacent shifts with packet boundaries and paired playback')
    mode.add_argument('--controls', action='store_true', help='Compare against independent VirtIO template and paired playback')
    args = parser.parse_args()
    root = args.root
    template = None
    if args.controls or args.standby_controls:
        report, raw = read(root, root/'android-virtio/p768-n4.json')
        template = learn([raw[c['start']:c['start']+c['frames']] for c in report['candidates']])
    results = {}
    # 只复算这两批完整录音。android-order/interrupted 未完成采集。
    groups = {
        'android-frame': ('default-', 'default-idle-', 'deferred-idle-',
                          'drawn-', 'drawn-idle-', 'immediate-'),
        'android-order': ('', 'warm-'),
    }
    if args.standby_controls:
        groups = {'android-standby': ('idle8-', 'adjacent-')}
    for group, prefixes in groups.items():
        for prefix in prefixes:
            for direction in ('forward', 'reverse'):
                directory = root / group / (prefix + direction)
                results[str(directory.relative_to(root))] = analyze(
                    directory, template, include_edges=args.standby_controls)
    print(json.dumps(dict(sorted(results.items())), indent=2))
