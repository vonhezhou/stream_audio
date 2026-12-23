"""Offline 48 kHz, 512-frame macOS callback timing against captured frame tags."""
import argparse
import json
from pathlib import Path
from statistics import median

from sequence_timing import correlate, read_trace


def render_offsets(lines):
    # 末帧下标决定所属周期。以 1/3 微秒计时，避免每个周期单独舍入。
    offsets = []
    for line in lines:
        if line.startswith('PCM_RENDER '):
            first, size, _, callback, _, _ = map(int, line.split()[1:])
            last = first + size - 1
            offsets.append((last, 3 * callback - (last // 512) * 32000))
    if not offsets:
        raise ValueError('Missing render callbacks')
    return offsets


def callback_phase(lines):
    offsets = render_offsets(lines)
    center = median(t for _, t in offsets)
    return [(last, (t - center) / 3) for last, t in offsets]


def compare(directory):
    events, lines = read_trace(directory)
    report = correlate(events, lines)
    start = events[0]
    if (start.get('platform') != 'macos' or start.get('segmentUs') != 384000
            or start.get('requests') != 33 or not start.get('renderTiming')
            or report['playbackFailed'] or report['gaps']):
        raise ValueError('Expected 33 complete mixed segments without supply gaps')
    phase = callback_phase(lines)
    late = [frame for frame, delta in phase if delta >= 16000 / 3]
    result = dict(pid=start['pid'], callbacks=len(phase), late=late,
                  maxDeviationUs=round(max(abs(t) for _, t in phase), 1), missing=None)
    # 无内容标签的对照只能判断时钟偏差，不能视作波形连续。
    if 'node' not in report:
        return result
    node = report['node']
    losses = node.get('replacements', [])
    if (node.get('frames') != 608256
            or node['unobservedFrames'] or node['changes'] != len(losses)):
        raise ValueError('Incomplete or shifted capture')
    missing = [(r['first'], r['frames']) for r in losses]
    if node.get('missingPrefixFrames'):
        missing.insert(0, (0, node['missingPrefixFrames']))
    result['missing'] = [
        dict(first=start, frames=size,
             callbackEnds=sum(start <= f < start+size for f, _ in phase),
             lateEnds=sum(start <= f < start+size for f in late))
        for start, size in missing]
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directories', nargs='+', type=Path)
    args = parser.parse_args()
    rows = [compare(d) for d in args.directories]
    print(json.dumps(rows, indent=2))
    if any(r['missing'] is None for r in rows):
        raise SystemExit('No frame tags for one or more captures. Phase only.')
    if any(r['missing'] for r in rows):
        raise SystemExit('Missing source frames. Callback phase is diagnostic only.')
