"""Locate mixed playback starvation in the verified prefix, including interrupted runs."""
from bisect import bisect_right
from collections import Counter
import json
from pathlib import Path
import sys

from scheduler_overlap import common_intervals, compare
from sequence_timing import correlate_blocks, main_cpu, observed_stalls, read_trace


def native_gaps(events, lines, stop):
    # 每次物理输出归零都必须有旧代完成位置和 Dart 已完成段数相互印证。
    segment = events[0]['segmentUs']
    base = generation = 0
    gaps = []
    resets = [e for e in events if e['phase'] == 'clockReset']
    previous = completed = None
    records = [line for line in lines if line.startswith(('PCM_TIMING ', 'PCM_SEND '))]
    for i, line in enumerate(records):
        if line.startswith('PCM_SEND completed '):
            if completed is not None:
                raise ValueError('Duplicate completion')
            completed = int(line.split()[2])
        if not line.startswith('PCM_TIMING '):
            continue
        _, state, *values = line.split()
        pos, observed, main, admitted, replied = map(int, values)
        if not 0 < observed <= main or pos < 0:
            raise ValueError('Invalid native timestamp or position')
        if state == 'buffering' and pos == 0:
            if generation:
                if generation > len(resets):
                    raise ValueError('Missing reset')
                reset = resets[generation-1]
                if (not completed or base + completed != reset['completed']*segment
                        or reset['gaps'] != len(gaps) or reset['opens'] != generation+1
                        or reset['positionUs'] != 0):
                    raise ValueError('Inconsistent output reset')
                base += completed
            generation += 1
            completed = None
        elif not generation or completed is not None or pos < previous[1]:
            raise ValueError('Invalid generation or position')
        if gaps and 'emptyToPlayingUs' not in gaps[-1]:
            gap = gaps[-1]
            # 重开前后的本地位置不同，必须换算成同一条连续时间线。
            if base + pos != gap['positionUs'] or observed < gap['epochUs']:
                raise ValueError('Missing recovery at the empty cursor')
            if state == 'playing':
                gap.update(emptyToPlayingUs=observed-gap['epochUs'], resumedOutput=generation)
        if (state == 'buffering' and pos and previous != (state, pos)
                and base + pos < events[0]['batches']*segment):
            sent = records[i+1].split() if i+1 < len(records) else []
            if (sent[:3] != ['PCM_SEND', state, str(pos)]
                    or not main <= int(sent[3]) <= int(sent[4])):
                raise ValueError('Missing matching send')
            gaps.append(dict(output=generation, positionUs=base+pos, epochUs=observed,
                             mainUs=main, sendUs=int(sent[3]),
                             lastAdmissionUs=admitted, lastReplyUs=replied))
        previous = state, pos
    reported = [e for e in events if e['phase'] == 'gap']
    if (generation != stop['opens'] or generation != len(resets)+1
            or len(gaps) != len(reported) or len(gaps) != stop['gaps']):
        raise ValueError('Unmatched output or gap')
    offset = [0] + [r['completed']*segment for r in resets]
    for gap, event in zip(gaps, reported):
        gap['dartUs'] = event['epochUs']
        if (event['opens'] != gap['output'] or not gap['sendUs'] <= event['epochUs'] <= stop['epochUs']
                or gap['positionUs'] != event['positionUs'] + offset[gap['output']-1]):
            raise ValueError('Mismatched native and Dart gap')
    return gaps


def recovery_stages(gaps, blocks, tail_read):
    # correlate_blocks 已核对连续前缀、块顺序和时钟。这里只分摊耗尽到恢复的墙钟，
    # 后继可能提前解码，不能把与前块重合的时间再算一次。
    clocks = [tuple(map(int, line.split()[2:])) for line in blocks]
    reads = [read for _, _, _, _, read in clocks]
    for gap in gaps:
        if 'emptyToPlayingUs' not in gap:
            raise ValueError('Missing recovery at the empty cursor')
        start = gap['epochUs']
        end = start + gap['emptyToPlayingUs']
        first = max(0, gap['nextBlock']['readUs'])
        if first > end-start:
            raise ValueError('Playback resumed before reading next block')
        previous = start
        to_ready = to_main = to_read = 0
        left, right = bisect_right(reads, start), bisect_right(reads, end)
        # 前一块必须在耗尽前已接纳，回执在主线程处理耗尽快照时采样。
        # 只有两者都落在同一对相邻读取之间，才能把它们归到这一块。
        block = gap['nextBlock']
        if block.get('offsetBytes') and block['readyUs'] > 0 and left and left < len(reads):
            admitted, reply = gap['lastAdmissionUs'], gap['lastReplyUs']
            if (reads[left] == start+block['readUs'] and reads[left-1] < admitted <= start
                    and admitted <= reply <= gap['mainUs'] and reply < start+block['readyUs']):
                gap['previousWrite'] = dict(admittedUs=admitted-start, replyUs=reply-start,
                                            replyToReadyUs=start+block['readyUs']-reply)
        # 只计算已标记的块，单独指出恢复前已读到未标记尾段的窗口。
        partial = tail_read is not None and tail_read <= end
        same_segment = 0
        crossed = False
        for index in range(left, right):
            offset, _, ready, main, read = clocks[index]
            if index > left or first == 0:
                crossed = crossed or offset == 0
                if not crossed:
                    same_segment += read-previous
            ready = max(ready, previous)
            main = max(main, previous)
            to_ready += ready-previous
            to_main += main-ready
            to_read += read-main
            previous = read
        gap['recovery'] = dict(reads=right-left, firstReadUs=first, partial=partial,
                               sameSegmentUs=same_segment, crossed=crossed,
                               laterReadsUs=previous-start-first, afterReadsUs=end-previous,
                               toReadyUs=to_ready, toMainUs=to_main, toReadUs=to_read)


def diagnose(events, lines):
    start = events[0]
    if start['mode'] != 'decoded' or start['segmentUs'] != 384000:
        raise ValueError('Expected 384 ms mixed playback')
    stop, = [e for e in events if e['phase'] in ('drained', 'interrupted')]
    gaps = native_gaps(events, lines, stop)
    # 只使用已标记的连续前缀。中断时下一段可能已经读到一半。
    count = stop['marks']
    inputs = [e for e in events if e['phase'] == 'input']
    if not 0 < count <= len(inputs) <= start['batches'] or stop['completed'] > count:
        raise ValueError('Inconsistent marked prefix')
    blocks = []
    total = 0
    tail_read = None
    for line in lines:
        if line.startswith('PCM_BLOCK '):
            if total >= count * 36864:
                tail_read = int(line.split()[6])
                break
            blocks.append(line)
            total += int(line.split()[3])
    correlate_blocks(blocks, count, gaps, inputs=inputs[:count])
    recovery_stages(gaps, blocks, tail_read)
    delays = [tuple(map(int, line.split()[2:])) for line in lines
              if line.startswith('PCM_DELAY main ')]
    stalls = observed_stalls(events)
    if stalls is None and any(e['phase'] == 'stall' for e in events):
        raise ValueError('Missing measured stall window')
    stalls = stalls or []
    for gap in gaps:
        t = gap['epochUs']
        gap['inStall'] = any(w['startUs'] <= t < w['endUs'] for w in stalls)
        gap['overlapsStall'] = any(w['startUs'] < t + gap['emptyToPlayingUs'] and t < w['endUs']
                                   for w in stalls)
        block = gap['nextBlock']
        if 'previousWrite' in gap:
            # 只算计时器回调长间隔的交集，期间主线程可能仍在执行其他任务。
            span = (gap['lastReplyUs'], t+block['readyUs'])
            overlap = common_intervals([delays, [span]], minimum=1)
            gap['previousWrite']['mainDelayOverlapUs'] = sum(b-a for a, b in overlap)
        if not block['offsetBytes']:
            request = inputs[block['segment']-1]
            block.update({key: request[key]-t for key in ('requestUs', 'allocationUs', 'submitUs')})
    result = dict(terminal=stop['phase'], marked=count, gaps=gaps)
    if start.get('taskPaging'):
        samples = main_cpu(lines, paging=True)
        for row in samples:
            begin, end = row['startUs'], row['endUs']
            # 长间隔与注入相交并不表示耗尽在注入内，保留原生耗尽时间独立归类。
            row['stallOverlapUs'] = sum(max(0, min(end, w['endUs']) - max(begin, w['startUs']))
                                        for w in stalls)
            row['gapStartsUs'] = [g['epochUs'] for g in gaps if begin <= g['epochUs'] < end]
        result['mainCpu'] = samples
    return result


def align(rows, runs):
    # 对照同一批 Dart 报告对应的原生时刻。负值表示原生耗尽早于交叠结束。
    matches = []
    for row in rows:
        end = row['endUs']
        if row['stallModes']:
            continue
        delays = row['nextDartGapAfterUs']
        if any(dt is None or dt > 500000 for dt in delays.values()):
            continue
        native = {}
        for mode, dt in delays.items():
            gap, = [g for g in runs[mode]['gaps'] if g['dartUs'] == end+dt]
            native[mode] = gap['epochUs']-end
        matches.append(dict(endUs=end, nativeAfterUs=native, dartAfterUs=delays,
                            nativeSpreadUs=max(native.values())-min(native.values()),
                            dartSpreadUs=max(delays.values())-min(delays.values())))
    return matches


def report(root):
    runs = {m: diagnose(*read_trace(root/str(m))) for m in (0, 200, 650)}
    for run in runs.values():
        run['outside'] = Counter(g['nextBlock']['phase'] for g in run['gaps'] if not g['inStall'])
    return dict(runs=runs, intervals=align(compare(root), runs))


if __name__ == '__main__':
    print(json.dumps(report(Path(sys.argv[1])), indent=2))
