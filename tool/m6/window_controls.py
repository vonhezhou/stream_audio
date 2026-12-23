"""Recompute the six staggered macOS short-window control groups from raw logs."""
import gzip
import json
from pathlib import Path
import sys

from run_scheduler import scheduler
from sequence_timing import correlate


def window_stats(mode, lines, report):
    expected = 'false' if mode == 'noRestore' else 'true'
    markers = [line for line in lines if line.startswith('WINDOW_MODE ')]
    if markers != [f'WINDOW_MODE {mode} {expected}']:
        raise ValueError('Window treatment missing or different from requested mode')
    # 主线程转发耗时按原生 playing 边界计算，排除位置 0 的预填。
    delays = []
    for line in lines:
        if line.startswith('PCM_TIMING playing '):
            _, _, position, native, main, _, _ = line.split()
            if int(position) > 0:
                delays.append(int(main) - int(native))
    if not delays or min(delays) < 0:
        raise ValueError('Missing or reversed playing clocks')
    encodes = report.get('windowEncodeUs', [])
    deliveries = report.get('windowDeliveryUs', [])
    if len(deliveries) != len(encodes):
        raise ValueError('Incomplete window clock')
    details = report['details']
    return dict(encodeUs=[b-a for a, b in encodes], deliveryUs=[b-a for a, b in deliveries],
                maxPlayingToMainUs=max(delays), gaps=len(details),
                duringEncode=sum(bool(d.get('windowAtEmptyUs')) for d in details),
                duringDelivery=sum(bool(d.get('windowPendingAtEmptyUs')) for d in details))


def analyze(root):
    rows = {}
    for trial, mode in enumerate(('default', 'noSnapshot', 'noRestore',
                                  'noRestore', 'noSnapshot', 'default'), 1):
        group = root / f'{trial}-{mode}'
        host = json.loads((group/'observer-12.json').read_text())
        rows[group.name] = {}
        for name in ('pcm-12', 'oggOpus-12', 'oggOpus-12-peer'):
            path = group / name
            events = list(map(json.loads, (path/'playback.jsonl').read_text().splitlines()))
            start = events[0]
            if (start['mode'] != name.split('-')[0] or start['segmentUs'] != 12000
                    or start['requests'] != 1800 or start['batches'] != 1800 or start['stallMs']):
                raise ValueError(f'Unexpected fixture in {path}')
            trace = path/'stderr.log'
            if trace.exists():
                lines = trace.read_text().splitlines()
            else:
                with gzip.open(path/'stderr.log.gz', 'rt') as f:
                    lines = f.read().splitlines()
            report = correlate(events, lines)
            report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
            if json.loads(json.dumps(report)) != json.loads((path/'timing.json').read_text()):
                raise ValueError(f'Archived timing mismatch in {path}')
            if (int((path/'exit-code').read_text()) != int(report['playbackFailed'])
                    or report['playbackFailed'] != bool(report['gaps'])):
                raise ValueError(f'Playback exit mismatch in {path}')
            rows[group.name][name] = window_stats(mode, lines, report)
    return rows


if __name__ == '__main__':
    result = analyze(Path(sys.argv[1]))
    print(json.dumps(result, indent=2))
    raise SystemExit(int(any(row['gaps'] for group in result.values() for row in group.values())))
