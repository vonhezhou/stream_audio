"""Summarize intra-request Ogg handoffs in a 384 ms mixed trace or complete prefix."""
import argparse
import json
from pathlib import Path

from sequence_timing import correlate_blocks, read_trace


def intervals(lines, through):
    if through < 3 or through % 3:
        raise ValueError('Expected a mixed prefix ending in Ogg')
    prefix, rows = [], []
    segment = 0
    for line in lines:
        if not line.startswith('PCM_BLOCK '):
            continue
        _, codec, *fields = line.split()
        offset, length, ready, main, read = map(int, fields)
        if offset == 0:
            segment += 1
            if segment > through:
                break
        prefix.append(line)
        if segment % 3:
            continue
        if not offset:
            row = dict(segment=segment, blocks=0, firstBytes=length, bytes=0,
                       toReadyUs=0, toMainUs=0, toReadUs=0, spanUs=0, maxIntervalUs=0)
            rows.append(row)
            first = read
        elif not rows:
            raise ValueError('Missing first block')
        else:
            row['toReadyUs'] += ready - previous
            row['toMainUs'] += main - ready
            row['toReadUs'] += read - main
            row['maxIntervalUs'] = max(row['maxIntervalUs'], read - previous)
        row['blocks'] += 1
        row['bytes'] += length
        row['spanUs'] = read - first
        previous = read
    correlate_blocks(prefix, through, [])
    return dict(requests=len(rows), blocks=sum(r['blocks'] for r in rows),
                bytes=sum(r['bytes'] for r in rows), last=rows[-1],
                slowest=max(rows, key=lambda r: r['spanUs']))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('through', type=int)
    args = parser.parse_args()
    print(json.dumps(intervals(read_trace(args.directory)[1], args.through), indent=2))
