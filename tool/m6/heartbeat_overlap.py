"""Compare sampled Dart timer intervals with independent playback clocks."""
from itertools import product
import json
from pathlib import Path
import sys

from sequence_timing import correlate, read_trace

MODES = (0, 200, 650)
RUNS = ('timing-1440-{}', 'scheduler-1440/{}', 'scheduler-wake-3360/{}',
        'block-long-1440/{}')
PERIOD = 20000


def heartbeats(rows):
    # progress 只保存最近一次延迟。相同心跳可出现在之后的多份快照里。
    result = {}
    previous = 0
    for row in rows:
        end = row.get('delayedAtUs', 0)
        if not end:
            continue
        delay = row['lastDelayUs']
        begin = end - PERIOD - delay
        if (delay < 10000 or end > row['epochUs'] or end < previous
                or result.setdefault(end, begin) != begin):
            raise ValueError('Inconsistent sampled timer')
        previous = end
    return result


def matches(samples, tolerance):
    for ends in product(*samples):
        if max(ends) - min(ends) > tolerance:
            continue
        starts = [sample[end] for sample, end in zip(samples, ends)]
        left, right = max(starts), min(ends)
        if left < right:
            yield dict(previousTickEstimateUs=starts, recoveryUs=ends,
                       previousSpreadUs=left-min(starts), recoverySpreadUs=max(ends)-right,
                       commonIntervalUs=[left, right])


def analyze(root, pattern):
    traces = [read_trace(root / pattern.format(ms)) for ms in MODES]
    samples, gaps, starts, pids = [], [], [], []
    for mode, (rows, lines) in zip(MODES, traces):
        head = rows[0]
        if (head['stallMs'] != mode or head['segmentUs'] != 384000
                or head['mode'] != 'decoded' or any(r['pid'] != head['pid'] for r in rows)):
            raise ValueError('Unexpected playback group')
        pids.append(head['pid'])
        starts.append(next(int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')))
        samples.append(heartbeats(rows))
        gaps.append(correlate(rows, lines)['details'])
    if len(set(pids)) != 3:
        raise ValueError('Repeated process')
    groups = list(matches(samples, 10000))
    for group in groups:
        left, right = group['commonIntervalUs']
        group['sincePlayingUs'] = [t-s for t, s in zip(group['recoveryUs'], starts)]
        group['gaps'] = []
        for mode, events, begin, end in zip(MODES, gaps, group['previousTickEstimateUs'],
                                            group['recoveryUs']):
            for event in events:
                empty = event['epochUs']
                if not left <= empty < right:
                    continue
                # 耗尽时的上一条 playing 可能仅是归档摘录。只使用紧邻的上一段末。
                main = None
                prior = event['previousPlayingPositionUs']
                if prior is not None and event['positionUs'] - prior == 384000 and not event['withinSegmentUs']:
                    main = empty - event['previousPlayingMainToEmptyUs']
                ack = event['lastAckRelativeToEmptyUs']
                group['gaps'].append(dict(
                    mode=mode, emptyUs=empty, planned=event['duringPlannedStall'],
                    sameHeartbeat=event['delayEndRelativeToEmptyUs'] == end-empty,
                    previousBoundaryMainUs=main,
                    mainAfterPreviousTickUs=None if main is None else main-begin,
                    lastAckUs=None if ack is None else empty+ack))
    return dict(pids=pids, sampled=list(map(len, samples)), nativeGaps=list(map(len, gaps)),
                aligned=groups)


if __name__ == '__main__':
    print(json.dumps({p: analyze(Path(sys.argv[1]), p) for p in RUNS}, indent=2))
