"""Compare the two prefilled API 33 playbacks with AudioFlinger write intervals."""
import argparse
from bisect import bisect_right
import gzip
import json
from pathlib import Path
import re

PERIOD = 1056
FRAMES = 24000


def parse_writes(text):
    # 专用模拟器。按线程关联 nRdy 和 write，另一条音轨残留的零值不参与归属。
    counts = re.search(r'entries-in-buffer/entries-written:\s*(\d+)/(\d+)', text)
    if not counts or counts[1] != counts[2]:
        raise ValueError('Missing or overwritten atrace buffer')
    pending, active, tracks = {}, {}, {}
    starts = {}
    for match in re.finditer(
            r'^\s*(AudioOut_\w+-\d+)\s+.*?\s(\d+\.\d+): tracing_mark_write: ([^\n]+)',
            text, re.MULTILINE):
        thread, stamp, event = match.groups()
        us = round(float(stamp) * 1000000)
        fields = event.split('|')
        if fields[0] == 'C' and fields[2].startswith('nRdy') and int(fields[3]) > 0:
            if thread in pending:
                raise ValueError('Overlapping ready tracks')
            pending[thread] = fields[2], int(fields[3])
        elif fields[0] == 'B':
            if thread in active:
                raise ValueError('Nested mixer interval')
            ready = pending.pop(thread, None)
            if fields[2] == 'write':
                starts.setdefault(thread, []).append(us)
            if ready and fields[2] == 'write':
                active[thread] = (*ready, us)
        elif fields[0] == 'E' and thread in active:
            track, remaining, start = active.pop(thread)
            rows = tracks.setdefault((thread, track), [])
            if remaining != FRAMES - len(rows) * PERIOD or us < start:
                raise ValueError('Unexpected mixer frame count or timestamp')
            rows.append((start, us))
    if (active or pending or len(tracks) != 2 or
            any(len(rows) != len(range(0, FRAMES, PERIOD)) for rows in tracks.values())):
        raise ValueError('Expected two complete 24000-frame mixer tracks')
    ordered = sorted(tracks.values())
    if ordered[0][-1][1] > ordered[1][0][0]:
        raise ValueError('Overlapping playbacks')
    return ordered, starts, {thread for thread, _ in tracks}


def writes(text):
    return parse_writes(text)[0]


def compare(intervals, report):
    channels = [c.get('trace') for c in report['channels']]
    if (report['period'] != PERIOD or len(channels) != 2 or not all(channels)
            or 'unresolved' in report or any(c['periods'] != len(intervals) for c in channels)
            or channels[0]['initialOffset'] != channels[1]['initialOffset']
            or channels[0]['changes'] != channels[1]['changes']):
        raise ValueError('Inconsistent stereo period trace')
    rows = []
    for change in channels[0]['changes']:
        i, residual = divmod(change['block'], PERIOD)
        if residual or not 0 < i < len(intervals) or change['previousBlock'] != (i-1)*PERIOD:
            raise ValueError('Shift cannot be assigned to a single mixer period')
        previous, current = intervals[i-1], intervals[i]
        # 只比较客体内部的相对时间，不假设 gRPC 和 atrace 有共同的时间原点。
        rows.append(dict(block=change['block'], delta=change['delta'],
                         sincePreviousStartUs=current[0]-previous[0],
                         writeUs=current[1]-current[0],
                         endFromFirstStartUs=current[1]-intervals[0][0],
                         sourceOffsetUs=i*22000))
    return dict(playback=report['playback'], periods=len(intervals),
                firstToLastEndUs=intervals[-1][1]-intervals[0][0], shifts=rows)


def span(parsed, reports):
    tracks, starts, threads = parsed
    if len(threads) != 1:
        raise ValueError('Cannot count periods across mixer threads')
    first, second = tracks
    # 两次首写之间还有不带正数 nRdy 的 write，不能只计第一遍的 23 次。
    times = starts[next(iter(threads))]
    if any(a >= b for a, b in zip(times, times[1:])):
        raise ValueError('Ambiguous mixer write order')
    start = times.index(first[0][0])
    periods = times.index(second[0][0]) - start
    if times[start:start+len(first)] != [a for a, _ in first]:
        raise ValueError('Unexpected extra write inside first playback')
    summaries = [compare(track, report) for track, report in zip(tracks, reports)]
    offsets = [report['channels'][0]['trace']['initialOffset'] for report in reports]
    if offsets[0] < 0 or offsets[1] < offsets[0] + FRAMES:
        raise ValueError('Invalid capture order')
    distance = offsets[1] - offsets[0]
    delta = sum(row['delta'] for row in summaries[0]['shifts'])
    return dict(order=[s['playback'] for s in summaries], mixerPeriods=periods,
                betweenWrites=periods-len(first), signalDistanceFrames=distance,
                excessFrames=distance-periods*PERIOD, firstShiftFrames=delta,
                residualFrames=distance-periods*PERIOD-delta,
                mixerStartGapUs=second[0][0]-first[0][0],
                mixerEndGapUs=second[-1][1]-first[-1][1],
                firstWriteUs=[track[0][1]-track[0][0] for track in tracks],
                trackSpanUs=[s['firstToLastEndUs'] for s in summaries])


def packet_breaks(lines):
    # 此夹具仅在显式等待八秒时允许回采停止。间隔只作分组，待机另查系统状态。
    times = [int(line.split()[0]) for line in lines]
    return [(i, b-a) for i, (a, b) in enumerate(zip(times, times[1:]), 1) if b-a > 1000000]


def analyze(directory, *, check_span=False, standby=False):
    with gzip.open(directory/'audio.trace.gz', 'rt') as f:
        parsed = parse_writes(f.read())
    reports = [json.loads((directory/(mode+'.json')).read_text()) for mode in ('single', 'split')]
    if [r['playback'] for r in reports] != ['single', 'split'] or (
            reports[0].get('splitFirst', False) != reports[1].get('splitFirst', False)):
        raise ValueError('Inconsistent playback order')
    if reports[0].get('splitFirst'):
        if [r.get('copyIndex') for r in reports] != [1, 0]:
            raise ValueError('Incorrect reverse copy indices')
        reports.reverse()
    if check_span or standby:
        from android_packets import packet_index

        lines = (directory/'packets.txt').read_text().splitlines()
        if reports[0]['frames'] != reports[1]['frames']:
            raise ValueError('Capture frame count mismatch')
        edges, _ = packet_index(lines, reports[0]['frames'])
        # 仅比较同一时钟内的间隔。首帧若正好落在分包边界，取后一包。
        indices = [bisect_right(edges, r['channels'][0]['trace']['initialOffset']) for r in reports]
        if indices[1] >= len(edges):
            raise ValueError('Missing packet for second signal')
        breaks = packet_breaks(lines)
        if standby:
            state = (directory/'between.txt').read_text().splitlines()
            devices = [line for line in state if line.startswith('Output thread ')]
            flags = [line.strip() for line in state if line.strip().startswith('Standby:')]
            if not devices or flags != ['Standby: yes'] * len(devices):
                raise ValueError('Output standby not confirmed')
            if len(breaks) != 1 or not indices[0] < breaks[0][0] <= indices[1]:
                raise ValueError('Missing unique packet break between signals')
            split, gap = breaks[0]
            boundary = edges[split-1]
            first = reports[0]['channels'][0]['trace']
            end = first['initialOffset'] + FRAMES + sum(c['delta'] for c in first['changes'])
            if end > boundary:
                raise ValueError('Packet break inside first signal')
            rows = []
            for track, report, part, base, frames in zip(
                    parsed[0], reports, [lines[:split], lines[split:]], [0, boundary],
                    [boundary, edges[-1]-boundary]):
                row = compare(track, report)
                _, prefix = packet_index(part, frames)
                row.update(prefix, signalFrame=report['channels'][0]['trace']['initialOffset']-base,
                           firstWriteUs=track[0][1]-track[0][0])
                rows.append(row)
            return dict(breakUs=gap, playbacks=rows)
        if breaks:
            raise ValueError('Cannot assume continuous output across a capture break')
        result = span(parsed, reports)
        a, b = (int(lines[i].split()[0]) for i in indices)
        result.update(packetIndices=indices, packetGapUs=b-a)
        return result
    return [compare(track, report) for track, report in zip(parsed[0], reports)]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--standby', action='store_true', help='Check the eight-second standby control')
    mode.add_argument('--span', action='store_true', help='Check the two signal starts against all mixer writes')
    args = parser.parse_args()
    result = analyze(args.directory, check_span=args.span, standby=args.standby)
    print(json.dumps(result, indent=2))
    if args.span and result['residualFrames']:
        raise SystemExit('Unexplained displacement between the two playbacks')
