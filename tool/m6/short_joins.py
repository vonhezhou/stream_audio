"""Compare short request submission times with captured macOS node seams."""
import argparse
import json
from pathlib import Path

from sequence_timing import clock_stats, correlate, read_trace


def joins(lines, frames, requests, node, details):
    # 回调可以迟到。只记录调度入口相对回调入口的位置，音频结论取自节点标签。
    if (node['frames'] != frames * requests or node['unobservedFrames']
            or node.get('missingPrefixFrames') or node.get('replacements')):
        raise ValueError('Expected complete source tags and node clock')
    zeros = {row['frame']: row['zeros'] for row in node['outsideGaps']}
    reported = set()
    for gap in details:
        pos = (gap['positionUs'] * 48000 + 999999) // 1000000
        reported.add(pos)
        if gap['node']['zeros']:
            zeros[pos] = gap['node']['zeros']
    if sum(zeros.values()) != node['zeroFrames']:
        raise ValueError('Unmatched silent frames')
    first, last, dequeued, returned = {}, {}, {}, {}
    for line in lines:
        if line.startswith('PCM_SUBMIT '):
            start, stamp = map(int, line.split()[1:])
            if start in returned:
                raise ValueError('Duplicate schedule return')
            returned[start] = stamp
    measured = bool(returned)
    returns = {}
    for line in lines:
        if not line.startswith('PCM_RENDER '):
            continue
        start, size, scheduled, callback, queued, _ = map(int, line.split()[1:])
        if measured:
            stamp = returned.pop(start, None)
            if stamp is None or stamp < scheduled or stamp > queued:
                raise ValueError('Missing or invalid schedule return')
            returns[start] = stamp
        if start % frames == 0:
            first[start] = scheduled
        if (start + size) % frames == 0:
            last[start + size] = callback
            dequeued[start + size] = queued
    if returned:
        raise ValueError('Unmatched schedule return')
    spans = []
    windows = []
    silent = []
    for pos in range(frames, requests * frames, frames):
        if pos not in first or pos not in last:
            raise ValueError('Missing request boundary in render trace')
        delta, count = first[pos] - last[pos], zeros.pop(pos, 0)
        spans.append((delta, count))
        row = dict(frame=pos, relativeUs=delta, zeros=count, reported=pos in reported,
                   callbackToQueueUs=dequeued[pos] - last[pos])
        if measured:
            row.update(returnRelativeUs=returns[pos] - last[pos],
                       returnRelativeToQueueUs=returns[pos] - dequeued[pos],
                       submitDurationUs=returns[pos] - first[pos])
        if pos > frames:
            # 两段准入时，上一段开始释放名额的参照是上上段的末块回调。
            window = last[pos] - last[pos - frames]
            windows.append(window)
            row.update(callbackWindowUs=window, previousCallbackToSubmitUs=window + delta)
        if count:
            silent.append(row)
    if zeros:
        raise ValueError('Silence inside request, not at seam')
    late = sum(delta >= 0 for delta, _ in spans)
    return dict(seams=len(spans), atOrAfterCallback=late, scheduleReturns=measured,
                silentAtOrAfter=sum(delta >= 0 and n > 0 for delta, n in spans),
                silentBefore=sum(delta < 0 and n > 0 for delta, n in spans),
                latestContinuousUs=max((d for d, n in spans if not n), default=None),
                callbackWindowsUnder1ms=sum(t < 1000 for t in windows),
                minCallbackWindowUs=min(windows, default=None), silent=silent)


def recovery(lines, expected=None):
    modes = [line.split()[1:] for line in lines if line.startswith('PCM_RESUME ')]
    expiry = [line.split()[1:] for line in lines if line.startswith('PCM_EXPIRED ')]
    # 早期回采没有策略字段。离线保留未知，现场要求与启动参数逐一匹配。
    if not modes and not expiry and expected is None:
        return None
    if len(modes) != 1 or len(modes[0]) != 2:
        raise ValueError('Expected one PCM_RESUME record')
    mode, warm = map(int, modes[0])
    if mode not in range(5) or (expected is not None and mode != expected):
        raise ValueError('Unexpected PCM recovery mode')
    if len(expiry) != int(mode in (3, 4)) or (expiry and len(expiry[0]) != 1):
        raise ValueError('Invalid PCM_EXPIRED records')
    expired = int(expiry[0][0]) if expiry else None
    if warm < 0 or (mode == 0 and warm) or (expired is not None and expired < 0):
        raise ValueError('Invalid PCM recovery counters')
    return dict(mode=mode, warm=warm, expired=expired)


def edge_trials(events, value):
    start = events[0]
    rows = [e for e in events if e['phase'] == 'supply']
    if (not value['scheduleReturns'] or not start.get('fixedSupply')
            or start['segmentUs'] != 12000 or start['requests'] != 630 or len(rows) != 208):
        raise ValueError('Incomplete edge supply timing')
    silence = {s['frame']: s for s in value['silent']}
    buckets = []
    last = 0
    for k, event in enumerate(rows):
        delay = 7 + k % 4
        segment = 4 + 3 * k
        begin, end = event['beginUs'], event['endUs']
        if (event['segment'] != segment or event['delayMs'] != delay
                or not last < begin < end):
            raise ValueError('Unexpected edge supply trial')
        last = end
        if k < 4:
            buckets.append(dict(delayMs=delay, trials=0, minWaitUs=end-begin, maxWaitUs=0,
                                silent=0, unreported=0, returnedBefore=0, crossed=0))
        bucket = buckets[k % 4]
        bucket['trials'] += 1
        bucket['minWaitUs'] = min(bucket['minWaitUs'], end-begin)
        bucket['maxWaitUs'] = max(bucket['maxWaitUs'], end-begin)
        # 延迟的是后继首写，其对应接缝在上一请求末尾。
        row = silence.pop((segment - 1) * 576, None)
        if row:
            bucket['silent'] += 1
            bucket['unreported'] += int(not row['reported'])
            bucket['returnedBefore'] += int(row['returnRelativeUs'] < 0)
            bucket['crossed'] += int(row['relativeUs'] < 0 <= row['returnRelativeUs'])
    return dict(delays=buckets, silentOtherSeams=len(silence))


def supply_path(events, lines, value):
    """Compare stage clocks with the previous callback, never infer silence from time."""
    start = events[0]
    # correlate 已核对解码器身份、块内偏移和累计接纳字节。首写按请求号关联。
    callbacks, schedules = {}, {}
    inputs = {e['segment']: e for e in events if e['phase'] == 'input'}
    blocks, admits, workers = [], [], []
    for line in lines:
        if line.startswith('PCM_RENDER '):
            pos, size, scheduled, callback, _, _ = map(int, line.split()[1:])
            callbacks[pos + size] = callback
            schedules[pos] = scheduled
        elif line.startswith('PCM_BLOCK '):
            offset, length, ready, main, read = map(int, line.split()[2:])
            if offset or length != 1152:
                raise ValueError('Expected one 12 ms Ogg block')
            blocks.append((ready, main, read))
        elif line.startswith('PCM_ADMIT '):
            admits.append(int(line.split()[-1]))
        elif line.startswith('PCM_INIT '):
            workers.append(tuple(map(int, line.split()[-2:])))
    if start.get('workerTiming') and not (
            len(inputs) == len(blocks) == len(admits) == len(workers) == start['requests']):
        raise ValueError('Incomplete edge worker clocks')
    silence = {s['frame'] for s in value['silent']}
    durations, crossings = {}, {}
    for row in events:
        if row['phase'] != 'supply':
            continue
        n = row['segment'] - 1
        pos = n * 576
        times = dict(waitEnd=row['endUs'])
        if start.get('supplyWriteTiming'):
            times['write'] = row['submitUs']
            if start.get('workerTiming'):
                if inputs[n+1]['submitUs'] != row['submitUs']:
                    raise ValueError('Mismatched edge write time')
                times['native'], times['worker'] = workers[n]
                times['ready'], times['main'], times['read'] = blocks[n]
                times['admit'] = admits[n]
        times['schedule'] = schedules[pos]
        if list(times.values()) != sorted(times.values()):
            raise ValueError('Reversed edge timing')
        for name, stamp in times.items():
            if name != 'waitEnd':
                durations.setdefault(name, []).append(stamp - previous)
            previous = stamp
        phase = next((k for k, t in times.items() if t >= callbacks[pos]), 'beforeCallback')
        counts = crossings.setdefault(phase, dict(trials=0, silent=0))
        counts['trials'] += 1
        counts['silent'] += int(pos in silence)
    return dict(firstAtOrAfterCallback=crossings,
                elapsedToStageUs={name: clock_stats(v) for name, v in durations.items()})


def report(directory):
    events, lines = read_trace(directory)
    start = events[0]
    if (start['platform'] != 'macos' or start['mode'] not in ('pcm', 'oggOpus')
            or not start.get('nodeClock') or start['requests'] != start['batches']):
        raise ValueError('Expected short macOS node trace')
    result = correlate(events, lines)
    value = joins(lines, start['segmentUs'] * 48000 // 1000000,
                  start['requests'], result['node'], result['details'])
    if start.get('edgeSupply'):
        value['edge'] = edge_trials(events, value)
        value['supplyPath'] = supply_path(events, lines, value)
    return dict(recovery=recovery(lines), **value)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directories', type=Path, nargs='+')
    args = parser.parse_args()
    print(json.dumps([dict(name=d.name, **report(d)) for d in args.directories], indent=2))
