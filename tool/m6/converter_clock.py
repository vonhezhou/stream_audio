"""Bound Dart gap delivery times against three concurrent CoreAudio traces."""
from collections import defaultdict
import gzip
import json
from pathlib import Path
import sys


def markers(events, count):
    # 每三段依次为 MP3、ADTS、Ogg。只前两种有 CoreAudio 日志。
    rows = defaultdict(list)
    for at, kind in events:
        rows[kind].append(at)
    if count % 3 or set(rows) != {'mp3', 'mp3Notice', 'aac', 'aacNotice'} or any(
            len(group) != count // 3 for group in rows.values()):
        raise ValueError('Missing or extra converter events')
    starts, notices = {}, {}
    for first, kind in enumerate(('mp3', 'aac'), 1):
        for i, (start, notice) in enumerate(zip(rows[kind], rows[kind+'Notice'])):
            index = i*3 + first
            if start >= notice or (i and notices[index-3] >= start):
                raise ValueError('Ambiguous converter order')
            starts[index], notices[index] = start, notice
    ordered = [starts[i] for i in sorted(starts)]
    if any(a >= b for a, b in zip(ordered, ordered[1:])):
        raise ValueError('Unexpected codec order')
    return starts, notices


def bounds(records, events, tolerance):
    count = records[0]['batches']
    if (records[0]['mode'] != 'decoded' or len({r['pid'] for r in records}) != 1
            or not any(r['phase'] == 'drained' and r['decoders'] == r['marks'] == count
                       and r['completed'] == count and r['opens'] == 1 for r in records)):
        raise ValueError('Incomplete decoded sequence')
    drained = [r for r in records if r['phase'] == 'drained']
    gaps = [r['gaps'] for r in records if r['phase'] == 'gap']
    if len(drained) != 1 or gaps != list(range(1, drained[0]['gaps']+1)):
        raise ValueError('Missing or reordered gap events')
    stalls = [r['stalls'] for r in records if r['phase'] == 'stall']
    if stalls != list(range(1, drained[0]['stalls']+1)):
        raise ValueError('Missing or reordered stall events')
    for key in ('elapsedUs', 'marks', 'decoders'):
        values = [r[key] for r in records if key in r]
        if any(a > b for a, b in zip([0] + values, values)):
            raise ValueError(f'Non-monotonic {key}')
    starts, notices = markers(events, count)
    lower, upper = [], []
    for event in records:
        if 'marks' not in event:
            continue
        marked, created = event['marks'], event['decoders']
        if not 0 <= marked <= created <= count:
            raise ValueError('Inconsistent sequence counters')
        # 最近已确认标记的文件已排空。尚未申请的解码器不可能已经开始转换。
        previous = marked if marked % 3 else marked - 1
        following = created + 1 if (created + 1) % 3 else created + 2
        if previous in notices:
            lower.append(notices[previous] - event['elapsedUs'] - tolerance)
        if following in starts:
            upper.append(starts[following] - event['elapsedUs'] + tolerance)
    if not lower or not upper or max(lower) > min(upper):
        raise ValueError('No consistent clock interval')
    return max(lower), min(upper)


def gap_phases(records, events, tolerance, native=None):
    """Relate converter markers to gap delivery, not to an inferred empty time."""
    low, high = bounds(records, events, tolerance)
    count = records[0]['batches']
    segment = records[0]['segmentUs']
    if segment != 384000 or records[0]['requests'] != count:
        raise ValueError('Expected 384 ms independent files')
    starts, notices = markers(events, count)
    gaps = [row for row in records if row['phase'] == 'gap']
    if native is not None and len(native) != len(gaps):
        raise ValueError('Missing native gap')
    result = []
    for index, row in enumerate(gaps):
        position = row['positionUs']
        if not (0 < position < count * segment and row['state'] == 'buffering'
                and row['bufferedUs'] == 0):
            raise ValueError('Invalid empty position')
        # 整段耗尽时，最后消费的帧属于前段。不得借用相邻段为 Ogg 补时间戳。
        current = (position - 1) // segment + 1
        if row['decoders'] < current:
            raise ValueError('Position ahead of decoder requests')
        start = low + row['elapsedUs']
        end = high + row['elapsedUs']
        item = dict(gapUs=row['elapsedUs'], segment=current,
                    codec=('oggOpus', 'mp3', 'adts')[current % 3],
                    playedUs=position - (current - 1) * segment,
                    atBoundary=position % segment == 0,
                    marked=row['marks'] >= current,
                    successorRequested=row['decoders'] > current)
        if native is not None:
            empty = native[index]
            if (empty['positionUs'] != position or empty['epochUs'] > row['epochUs']
                    or not start <= row['epochUs'] <= end):
                raise ValueError('Mismatched native gap')
            item['deliveryUs'] = row['epochUs'] - empty['epochUs']
        for key, marker in [('start', starts.get(current)), ('notice', notices.get(current)),
                            ('nextStart', starts.get(current+1))]:
            if marker is None:
                continue
            # 已有的原点区间外再计一次单条系统日志的容差。
            interval = [marker - end - tolerance, marker - start + tolerance]
            item[key + 'RelativeUs'] = interval
            if native is not None:
                item[key + 'RelativeToEmptyUs'] = marker - empty['epochUs']
        result.append(item)
    return result


def compare(events, logs, tolerance):
    origins = {ms: bounds(log, events[log[0]['pid']], tolerance) for ms, log in logs.items()}
    gaps = {ms: [row['elapsedUs'] for row in log if row['phase'] == 'gap']
            for ms, log in logs.items()}
    # 使用区间两端的最坏时差。仅做单向邻近性判断，不认为同一故障。
    def worst(at, ms):
        low, high = origins[0]
        a, b = origins[ms]
        return min((max(abs(at + high - t - a), abs(at + low - t - b))
                    for t in gaps[ms]), default=None)

    pairs = [dict(gapUs=at, near200Us=worst(at, 200), near650Us=worst(at, 650))
             for at in gaps[0]]
    evidence = []
    for limit in (50000, 100000, 200000):
        near = [[p[k] is not None and p[k] <= limit for k in ('near200Us', 'near650Us')]
                for p in pairs]
        evidence.append(dict(limitUs=limit, either=sum(map(any, near)), both=sum(map(all, near))))
    # 计算到任何一次计划停顿开始的最短可能距离。旧日志未记录实际唤醒。
    low, high = origins[0]
    nearest = min((max(0, at + low - start - origins[ms][1],
                      start + origins[ms][0] - at - high)
                  for at in gaps[0] for ms in (200, 650)
                  for start in (r['elapsedUs'] for r in logs[ms] if r['phase'] == 'stall')), default=None)
    phases = {ms: gap_phases(logs[ms], events[logs[ms][0]['pid']], tolerance)
              for ms in (0, 200)}
    return dict(toleranceUs=tolerance, originsUs=origins, pairs=pairs, phases=phases,
                proximity=evidence, minimumDistanceToStallStartUs=nearest)


def load_events(path):
    events = defaultdict(list)
    with gzip.open(path, 'rt') as source:
        for line in source:
            t, pid, kind = line.split()
            events[int(pid)].append((int(t), kind))
    return events


def check_delivery(phases):
    counts = {}
    for key in ('start', 'notice', 'nextStart'):
        before = after = ambiguous = 0
        between = []
        for item in phases:
            if key + 'RelativeUs' not in item:
                continue
            lo, hi = item[key + 'RelativeUs']
            offset = item[key + 'RelativeToEmptyUs']
            actual = offset - item['deliveryUs']
            if not lo <= actual <= hi:
                raise ValueError('Marker outside estimated delivery interval')
            before += hi < 0
            after += lo > 0
            ambiguous += lo <= 0 <= hi
            if actual < 0 < offset:
                between.append(dict(segment=item['segment'], afterEmptyUs=offset,
                                    beforeDeliveryUs=-actual))
        counts[key] = dict(before=before, after=after, ambiguous=ambiguous,
                           betweenEmptyAndDelivery=between)
    return counts


def validate(root, tolerance):
    # 独立的两轮记录。推算时不读取 Dart 绝对时间，事后才与已知值核对。
    events = load_events(root/'reference-us.txt.gz')
    checks = []
    for pattern in ('timing-1440-{}', 'scheduler-wake-3360/{}'):
        for ms in (0, 200, 650):
            path = root.parent/pattern.format(ms)/'playback.jsonl'
            records = [json.loads(line) for line in path.read_text().splitlines()]
            pid = records[0]['pid']
            native = json.loads((path.parent/'timing.json').read_text())['details']
            phases = gap_phases(records, events[pid], tolerance, native)
            low, high = bounds(records, events.pop(pid), tolerance)
            observed = [r['epochUs'] - r['elapsedUs'] for r in records if 'epochUs' in r]
            margin = min(min(observed) - low, high - max(observed))
            if margin < 0:
                raise ValueError(f'Clock estimate excludes known origin for {pid}')
            checks.append(dict(pid=pid, observations=len(observed), widthUs=high-low,
                               minimumMarginUs=margin,
                               delivery=check_delivery(phases)))
    if events:
        raise ValueError('Unexpected reference process')
    return checks


def calibration(root):
    # 仅第二轮调用和系统日志共用 mach_continuous_time 原点。
    probes = json.loads((root/'calibration.json').read_text())
    if len(probes) != 2 or any(p['terminal'] != 'completed 18 6912000 gaps 0' for p in probes):
        raise ValueError('Incomplete calibration')
    probe, = [p for p in probes if p['sharedOrigin']]
    pairs = probe['pairs']
    if (probe['callUnit'] != 'ticks' or probe['noticeUnit'] != 'ticks'
            or [(p['index'], p['kind']) for p in pairs] != [
                (i, 'mp3' if i % 3 == 1 else 'adts') for i in range(1, 19) if i % 3]
            or any(p['end'] < p['start'] for p in pairs)):
        raise ValueError('Invalid calibration pairs')
    ticks = probe['ticksPerUs']
    def offsets(key):
        values = [(p['notice'] - p[key]) / ticks for p in pairs]
        return [min(values), max(values)]
    return dict(pairs=len(pairs), fromStartUs=offsets('start'), fromEndUs=offsets('end'))


def analyze(root):
    events = load_events(root/'events-us.txt.gz')
    logs = {}
    for ms in (0, 200, 650):
        path = root.parents[1]/'2026-12-20'/f'mac-mix-{ms}'/'playback.jsonl'
        logs[ms] = [json.loads(line) for line in path.read_text().splitlines()]
        if logs[ms][0]['stallMs'] != ms:
            raise ValueError('Unexpected stall configuration')
    if len(events) != 3 or set(events) != {log[0]['pid'] for log in logs.values()}:
        raise ValueError('Unexpected process set')
    return dict(calibration=calibration(root), comparisons=[
        dict(compare(events, logs, us), validation=validate(root, us))
        for us in (1000, 10000)])


if __name__ == '__main__':
    print(json.dumps(analyze(Path(sys.argv[1])), indent=2))
