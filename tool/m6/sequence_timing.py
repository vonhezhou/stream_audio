"""Correlate macOS diagnostic PCM transitions with Dart delivery, in microseconds."""
import gzip
import json
from pathlib import Path
import sys


def handoff_trials(events, lines, details):
    trigger = events[0]['trigger']
    if events[0]['stallMs'] != 320 or events[0]['segmentUs'] != 384000:
        raise ValueError('Invalid handoff configuration')
    phases = ['oggLead', 'adtsFirst']
    actions = [e for e in events if e['phase'] in phases + ['stall', 'wake']]
    # correlate_blocks 已校验文件顺序、偏移、字节数及块时钟。
    blocks = {}
    for line in lines:
        if line.startswith('PCM_BLOCK '):
            _, codec, *fields = line.split()
            offset, length, ready, main, read = map(int, fields)
            if offset == 0:
                blocks[len(blocks)+1] = []
            blocks[len(blocks)].append((codec, ready, main, read, length//2))
    if len(blocks) != events[0]['batches'] or len(blocks) < 29:
        raise ValueError('Incomplete handoff block trace')
    result = []
    for i in range(5):
        mp3 = 4 + 6*i
        tail, head = blocks[mp3][-1], blocks[mp3+1][0]
        if (tail[0], head[0]) != ('mp3', 'adts'):
            raise ValueError('Missing MP3 tail or ADTS head')
        trial = dict(segment=mp3, mp3TailMinusAdtsHeadUs=tail[1]-head[1])
        for phase, mode in zip(phases, ('lead', 'adts')):
            if not actions or actions[0]['phase'] != phase:
                raise ValueError('Missed handoff trigger')
            event = actions.pop(0)
            at = event['epochUs']
            if phase == 'oggLead':
                if not ((mp3-2)*384000 < event['positionUs'] < (mp3-1)*384000
                        and event['state'] == 'playing' and 450000 <= event['bufferedUs'] <= 500000):
                    raise ValueError('Invalid Ogg lead')
            elif not (event['decoders'] == mp3+1 and head[2] <= at <= head[3]):
                raise ValueError('Wrong ADTS first block')
            info = dict(epochUs=at, positionUs=event['positionUs'], bufferedUs=event['bufferedUs'],
                        marks=event['marks'], decoders=event['decoders'])
            if trigger in ('paired', mode):
                if [a['phase'] for a in actions[:2]] != ['stall', 'wake']:
                    raise ValueError('Missing handoff pause')
                start, end = actions.pop(0)['epochUs'], actions.pop(0)['epochUs']
                if not at <= start < end:
                    raise ValueError('Invalid handoff clock')
                info.update(startUs=start, durationUs=end-start, emptyPositionsUs=[
                    gap['positionUs'] for gap in details if start <= gap['epochUs'] < end])
            trial[phase] = info
        # 只量到插件读取解码窗口，不能推断该块已播放或已经全部接收。
        second = trial['adtsFirst']
        cutoff = second.get('startUs', second['epochUs'])
        read = sum(b[4] for b in blocks[mp3] if b[3] <= cutoff)
        trial['mp3ReadFrames'] = read
        cursor = (mp3-1)*384000 + read*1000000//48000
        trial['emptyMinusReadUs'] = [pos-cursor for pos in second.get('emptyPositionsUs', [])]
        result.append(trial)
    if actions:
        raise ValueError('Unexpected handoff event')
    return result


def fixed_windows(events, details):
    start = events[0]
    trigger = start['trigger']
    segment = start['segmentUs']
    actions = [e for e in events if e['phase'] in ('stall', 'wake')]
    if (trigger not in ('boundary', 'full') or len(actions) != 12
            or start['stallMs'] not in (320, 430, 650)):
        raise ValueError('Missing fixed-position trials or invalid configuration')
    trials = []
    for i in range(6):
        stall, wake = actions[2*i:2*i+2]
        anchor = (3 + 5*i) * segment
        offset = stall['positionUs'] - anchor
        duration = wake['wallUs'] - stall['wallUs']
        if (stall['phase'] != 'stall' or wake['phase'] != 'wake'
                or stall['stalls'] != i+1 or wake['stalls'] != i+1
                or stall['state'] != 'playing' or not 0 < stall['bufferedUs'] <= 500000
                or (trigger == 'boundary' and offset != 0)
                or (trigger == 'full' and not (0 < offset < segment and stall['bufferedUs'] >= 450000))
                or duration < start['stallMs'] * 1000
                or abs(wake['epochUs'] - stall['epochUs'] - duration) > 1000):
            raise ValueError(f'Invalid fixed-position trial {i+1}')
        hits = [g for g in details if stall['epochUs'] <= g['epochUs'] < wake['epochUs']]
        trials.append(dict(positionUs=stall['positionUs'], bufferedUs=stall['bufferedUs'],
                           durationUs=duration, marks=stall['marks'], decoders=stall['decoders'],
                           emptyPositionsUs=[g['positionUs'] for g in hits]))
    return trials


def paging_delta(before, after):
    if min(before) < 0 or any(b < a for a, b in zip(before, after)):
        raise ValueError('Invalid task paging counters')
    return {name: b-a for name, a, b in zip(('faults', 'pageins', 'cowFaults'), before, after)}


def main_cpu(lines, *, paging=False):
    # 以延迟记录的两个原始时间戳配对。进程时间可由多个线程同时累计。
    delays = [tuple(map(int, line.split()[2:])) for line in lines
              if line.startswith('PCM_DELAY main ')]
    previous = None
    samples = []
    for line in lines:
        if not line.startswith('PCM_CPU '):
            continue
        start, end, elapsed, thread, process, *pages = map(int, line.split()[1:])
        if len(pages) != (6 if paging else 0):
            raise ValueError('Missing or unexpected task paging counters')
        if not 0 < start < end or elapsed <= 0 or min(thread, process) < 0:
            raise ValueError('Invalid main CPU interval')
        samples.append(dict(startUs=start, endUs=end, elapsedUs=elapsed,
                            threadUs=thread, processUs=process))
        if paging:
            # 原始样本保留两端，读取失败、计数回退均不能记作零增量。
            before, after = pages[:3], pages[3:]
            samples[-1]['taskPaging'] = paging_delta(before, after)
            if previous is not None:
                # 相邻两条长间隔之间可能有大量正常回调，此期间的计数不归给任一长间隔。
                since = samples[-2]['endUs']
                if since == start and previous != before:
                    raise ValueError('Inconsistent paging counters at shared tick')
                if since < start:
                    samples[-1]['betweenDelays'] = dict(
                        startUs=since, endUs=start, taskPaging=paging_delta(previous, before))
            previous = after
    if (delays != [(r['startUs'], r['endUs']) for r in samples]
            or any(a[1] > b[0] for a, b in zip(delays, delays[1:]))):
        raise ValueError('Mismatched main CPU and timer intervals')
    return samples


def observed_stalls(events):
    # 历史诊断只有起点。保留空值，不用设定时长代替实际唤醒时刻。
    if not any(row['phase'] == 'wake' for row in events):
        return None
    rows = [row for row in events if row['phase'] in ('stall', 'wake')]
    windows = []
    if len(rows) % 2:
        raise ValueError('Missing wake or stall')
    for i in range(0, len(rows), 2):
        start, end = rows[i:i+2]
        duration = end['wallUs'] - start['wallUs']
        if (start['phase'] != 'stall' or end['phase'] != 'wake' or
                start['stalls'] != end['stalls'] or start['stalls'] != i//2 + 1 or
                duration < events[0]['stallMs'] * 1000 or
                abs(end['epochUs'] - start['epochUs'] - duration) > 1000):
            raise ValueError('Unpaired stall or inconsistent wake clock')
        windows.append(dict(startUs=start['epochUs'], endUs=end['epochUs'], durationUs=duration))
    return windows


def short_admissions(transitions, segment):
    # 仅对相邻、完整且未耗尽的播放边界统计。排除起播预填和恢复后的同位置通知。
    distribution = {}
    invalid = 0
    for i in range(1, len(transitions)):
        prev, current = transitions[i-1:i+1]
        if (prev[0] != 'playing' or current[0] != 'playing' or prev[1] == 0
                or current[1] - prev[1] != segment
                or (i >= 2 and transitions[i-2][0] == 'buffering')):
            continue
        # admitted 是记录当前边界时最后接受的写入，不推断具体解码包的耗时。
        elapsed = current[4] - prev[2]
        if elapsed < 0 or current[4] > current[2]:
            invalid += 1
            continue
        bucket = elapsed // 1000
        distribution[bucket] = distribution.get(bucket, 0) + 1
    return dict(count=sum(distribution.values()), outsideInterval=invalid,
                byMillisecond=dict(sorted(distribution.items())))


def correlate_blocks(lines, count, gaps, stalls=(), *, short_us=None, inputs=None):
    """Match empty cursors to the next 48 kHz mono s16le block without using delivery order."""
    by_position = {g['positionUs']: g for g in gaps}
    size = 18432 * 2 if short_us is None else short_us * 48000 // 1000000 * 2
    admits = iter(line for line in lines if line.startswith('PCM_ADMIT '))
    previous_admit = previous_submit = 0
    if inputs is not None and len(inputs) != count:
        raise ValueError('Incomplete decoder input timing')
    total = blocks = matched = previous = 0
    long_reads = []
    maxima = dict(boundaryUs=0, insideUs=0, toReadyUs=0, toMainUs=0, toReadUs=0)
    for line in lines:
        if not line.startswith('PCM_BLOCK '):
            continue
        _, codec, *fields = line.split()
        offset, length, ready, main, read = map(int, fields)
        index, expected = divmod(total, size)
        expected_codec = 'oggOpus' if short_us else ('mp3', 'adts', 'oggOpus')[index % 3]
        if (codec != expected_codec or offset != expected
                or length <= 0 or length % 2 or offset + length > size
                or not 0 < ready <= main <= read or read < previous or (offset and ready < previous)):
            raise ValueError('Invalid decoded block order or clock')
        if inputs is not None and not offset:
            if index >= len(inputs):
                raise ValueError('Unexpected decoder input')
            row = inputs[index]
            request, allocation, submit = (row[k] for k in ('requestUs', 'allocationUs', 'submitUs'))
            if (row['segment'] != index+1 or not previous_submit < request <= allocation <= submit <= ready):
                raise ValueError('Invalid decoder input order or clock')
            previous_submit = submit
        if previous:
            # 后继首块允许在前段读完前就绪，只对同一解码器相邻块分解耗时。
            delay = read - previous
            key = 'insideUs' if offset else 'boundaryUs'
            maxima[key] = max(maxima[key], delay)
            stages = {}
            if offset:
                stages = dict(toReadyUs=ready-previous, toMainUs=main-ready, toReadUs=read-main)
                for name, value in stages.items():
                    maxima[name] = max(maxima[name], value)
            if delay >= 100000:
                overlap = sum(max(0, min(read, w['endUs']) - max(previous, w['startUs']))
                              for w in stalls)
                long_reads.append(dict(segment=index+1, codec=codec, offsetBytes=offset,
                                       startUs=previous, durationUs=delay,
                                       stallOverlapUs=overlap, **stages))
        if short_us:
            admission = next(admits, None)
            if not admission:
                raise ValueError('Missing PCM admission')
            end, accepted, admitted = map(int, admission.split()[1:])
            # 一个输出只有一次在途写入。解码可预取，窗口读取必须等前次写入确认。
            if (end != total + length or accepted != length or read < previous_admit
                    or admitted < read):
                raise ValueError('Mismatched PCM admission or clock')
            previous_admit = admitted
            maxima['readToAdmitUs'] = max(maxima.get('readToAdmitUs', 0), admitted-read)
        position = total // 2 * 1000000 // 48000
        if position in by_position:
            gap = by_position[position]
            empty = gap['epochUs']
            phase = ('beforeReady' if empty < ready else 'toMain' if empty < main
                     else 'toRead' if empty < read else 'afterRead')
            gap['nextBlock'] = dict(segment=index+1, codec=codec, offsetBytes=offset,
                                    phase=phase, readyUs=ready-empty, mainUs=main-empty,
                                    readUs=read-empty)
            if short_us:
                block = gap['nextBlock']
                block['admittedUs'] = admitted-empty
                if inputs is not None and not offset:
                    block.update(requestUs=request-empty, allocationUs=allocation-empty,
                                 submitUs=submit-empty)
                    if phase == 'beforeReady':
                        block['phase'] = ('beforeRequest' if empty < request else
                                          'toAllocation' if empty < allocation else
                                          'toSubmit' if empty < submit else 'toReady')
                if phase == 'afterRead':
                    block['phase'] = 'toAdmit' if empty < admitted else 'afterAdmit'
            matched += 1
        previous = read
        total += length
        blocks += 1
    if next(admits, None) is not None:
        raise ValueError('Unexpected PCM admission')
    if total != count * size or matched != len(gaps):
        raise ValueError('Incomplete trace or empty inside a decoded block')
    return dict(blocks=blocks, maxReadIntervals=maxima, longReadIntervals=long_reads)


def clock_stats(data):
    data.sort()
    return dict(p50=data[(len(data)-1)//2], p99=data[(len(data)*99-1)//100],
                maximum=data[-1], atLeast1ms=sum(v >= 1000 for v in data))


def dart_replies(events, marked=None):
    enabled = events[0].get('dartHandoff')
    rows = []
    segment = 0
    for row in events:
        if row['phase'] != 'blockReply':
            continue
        if not enabled:
            raise ValueError('Unexpected Dart handoff')
        if not row['offset']:
            segment += 1
            if marked is not None and segment > marked:
                break
        rows.append(row)
    return rows if enabled else None


def block_handoff(lines, intervals, *, resets=(), dart=None):
    # 已由 correlate_blocks 校验解码窗口的连续前缀。一个输出同时只有一次写入，
    # 每一段的首块可以提前准备，不可与上一段末块的解码确认拼成同一条链。
    acks = iter(line.split() for line in lines if line.startswith('PCM_ACK '))
    starts = iter(line.split() for line in lines if line.startswith('PCM_NEXT '))
    slow = {(row['segment'], row['offsetBytes']): row for row in intervals}
    replies = iter(dart) if dart is not None else None
    bridge = ('replyToDart', 'dartToSend', 'sendToAccept') if replies is not None else ('replyToAccept',)
    samples = {name: [] for name in ('readToAdmit', 'admitToReply', *bridge, 'acceptToWorker', 'workerToReady')}
    total = segment = previous_reply = source = 0
    for line in lines:
        if not line.startswith('PCM_BLOCK '):
            continue
        _, codec, offset, length, ready, _, read = line.split()
        offset, length, ready, read = map(int, (offset, length, ready, read))
        if offset:
            start = next(starts, None)
            if not start or start[1:3] != [codec, str(offset)]:
                raise ValueError('Missing or mismatched decoder acknowledgement')
            entered, worker = map(int, start[3:])
            if not previous_reply <= entered <= worker <= ready:
                raise ValueError('Invalid decoder acknowledgement clock')
            samples[bridge[-1]].append(entered-previous_reply)
            samples['acceptToWorker'].append(worker-entered)
            samples['workerToReady'].append(ready-worker)
            if (segment, offset) in slow:
                slow[segment, offset]['handoffUs'] = {k: v[-1] for k, v in samples.items()}
        else:
            if segment in resets:
                total = 0
            segment += 1
        ack = next(acks, None)
        total += length
        if not ack or ack[1:3] != [str(total), str(length)]:
            raise ValueError('Missing or mismatched PCM write acknowledgement')
        admitted, reply = map(int, ack[3:])
        if not previous_reply <= read <= admitted <= reply:
            raise ValueError('Invalid PCM write acknowledgement clock')
        samples['readToAdmit'].append(admitted-read)
        samples['admitToReply'].append(reply-admitted)
        previous_reply = reply
        if replies is not None:
            row = next(replies, None)
            if (not row or row['offset'] != offset or row['length'] != length
                    or (row['source'] != source if offset else row['source'] <= source)):
                raise ValueError('Missing or mismatched Dart handoff')
            source = row['source']
            received, sent = row['receivedUs'], row['acceptUs']
            if not reply <= received <= sent:
                raise ValueError('Invalid Dart handoff clock')
            samples['replyToDart'].append(received-reply)
            samples['dartToSend'].append(sent-received)
            previous_reply = sent
    if replies is not None and next(replies, None):
        raise ValueError('Unexpected Dart handoff')
    if next(acks, None) or next(starts, None):
        raise ValueError('Unexpected handoff acknowledgement')
    return dict(writes=len(samples['readToAdmit']), adjacent=len(samples['workerToReady']),
                durationsUs={k: clock_stats(v) for k, v in samples.items() if v})


def worker_timing(inputs, lines, details):
    # 解码队列初始化和打开回执可重叠。
    native = [line.split()[1:] for line in lines if line.startswith('PCM_INIT ')]
    first = [int(fields[4]) for fields in (line.split() for line in lines if line.startswith('PCM_BLOCK '))
             if int(fields[2]) == 0]
    if not inputs or len(inputs) != len(native) or len(first) != len(native):
        raise ValueError('Incomplete decoder worker trace')
    gaps = {g['nextBlock']['segment']: g for g in details if not g['nextBlock']['offsetBytes']}
    samples = {}
    for index, (row, values, ready) in enumerate(zip(inputs, native, first), 1):
        player, begin, end, entered, worker = map(int, values)
        submit = row['submitUs']
        d = row['opening']
        if (player != d['id'] or not d['openSendUs'] <= begin <= end <= worker
                or not submit <= entered <= worker <= ready):
            raise ValueError('Invalid worker ordering or decoder identity')
        stages = dict(initialization=end-begin, submitToNative=entered-submit,
                      nativeToWorker=worker-entered, workerToReady=ready-worker,
                      remainingInitAtSubmit=max(0, end-submit), remainingInitAtEntry=max(0, end-entered))
        for key, value in stages.items():
            samples.setdefault(key, []).append(value)
        if index in gaps:
            g = gaps[index]
            at = g['epochUs']
            phase = (None if at < submit or at >= ready else
                     'submitToNative' if at < entered else 'nativeToWorker' if at < worker else 'workerToReady')
            g['worker'] = dict(phase=phase, durationsUs=stages)
    return dict(count=len(inputs), pendingAtSubmit=sum(v > 0 for v in samples['remainingInitAtSubmit']),
                pendingAtEntry=sum(v > 0 for v in samples['remainingInitAtEntry']),
                durationsUs={k: clock_stats(v) for k, v in samples.items()})


def opening_timing(inputs, lines, details):
    """Join each decoder's fresh player ID and reusable channel slot to one input."""
    native = [line.split()[1:] for line in lines if line.startswith('PCM_OPEN ')]
    if not inputs or len(native) != len(inputs):
        raise ValueError('Incomplete decoder opening trace')
    names = ('toCreate', 'createDispatch', 'create', 'createReply', 'toListen',
             'listenDispatch', 'listen', 'readyDelivery', 'toOpen', 'openDispatch',
             'open', 'openReply', 'toSubmit')
    samples = {name: [] for name in (*names, 'total')}
    previous = 0
    gaps = {g['nextBlock']['segment']: g for g in details if not g['nextBlock']['offsetBytes']}
    for index, (row, values) in enumerate(zip(inputs, native), 1):
        player, slot, created, reply, listen, ready, opened, accepted = map(int, values)
        d = row.get('opening') or {}
        if (row['segment'] != index or player <= previous or slot < 0 or slot > 1
                or player != d.get('id') or player != d.get('readyId') or slot != d.get('slot')):
            raise ValueError('Mismatched decoder opening identity')
        clocks = [row['allocationUs'], d['createSendUs'], created, reply, d['createReplyUs'],
                  d['listenSendUs'], listen, ready, d['readyReceiveUs'], d['openSendUs'],
                  opened, accepted, d['openReplyUs'], row['submitUs']]
        if clocks[0] <= 0 or clocks != sorted(clocks):
            raise ValueError('Reversed decoder opening clock')
        previous = player
        stages = {name: b-a for name, a, b in zip(names, clocks, clocks[1:])}
        stages['total'] = clocks[-1]-clocks[0]
        for name, elapsed in stages.items():
            samples[name].append(elapsed)
        if index in gaps:
            gap = gaps[index]
            at = gap['epochUs']
            phase = next((name for name, a, b in zip(names, clocks, clocks[1:])
                          if a <= at < b), None)
            gap['opening'] = dict(player=player, slot=slot, phase=phase, durationsUs=stages)
    return dict(count=len(inputs), durationsUs={k: clock_stats(v) for k, v in samples.items()})


def node_clock(lines, duration_us, details, *, measure_span=False):
    """Check frame tags before mixing. Keep missing tap time separate from captured zeros."""
    from bisect import bisect_right

    starts, samples = [], []
    expected = captured = blocks = missing_host = 0
    previous_sample = last_end = last_capture = None
    host_start = host_end = previous_host = gap_start = None
    changes = {}
    replacements = []
    prefix = 0
    for line in lines:
        if line.startswith('PCM_NODE_INVALID'):
            raise ValueError('Invalid or overflowing node tap')
        if not line.startswith('PCM_NODE '):
            continue
        _, when, host, size, *runs = line.split()
        when, host, size = int(when), int(host), int(size)
        if size <= 0 or (previous_sample is not None and when < previous_sample):
            raise ValueError('Overlapping or invalid tap buffers')
        blocks += 1
        missing_host += host == -1
        if measure_span:
            if host < 0 or (previous_host is not None and host <= previous_host):
                raise ValueError('Missing or unordered node host clock')
            previous_host = host
            # 若静音从新块首帧开始，优先取本块实际时间，不从上一块外推。
            if when == last_end:
                gap_start = host
        cursor = 0
        for run in runs:
            offset, source, length = map(int, run.split(':'))
            if source < expected or offset < cursor or length < 1 or offset + length > size:
                raise ValueError('Missing, repeated or invalid node frame tag')
            # 跨进程只比较同机 tap 的 hostTime。排除起播前静音和 EOF 尾垫。
            if measure_span:
                run_start = host + round(offset * 1000000 / 48000)
                if host_start is None:
                    host_start = run_start
            sample = when + offset
            if last_end is None and source > 0:
                # 起播前可能有静音，首个标签只能证明缺号，不能反推精确静音区间。
                if sample != captured + offset or captured + offset < source:
                    raise ValueError('Incomplete node prefix capture')
                prefix = expected = source
            if source > expected:
                # 仅在回采覆盖整个缺口且零样本等长时，才可定位被替换的内容。
                lost = source - expected
                if (last_end is None or sample-last_end != lost
                        or captured+offset-last_capture != lost):
                    raise ValueError('Unmatched missing node frame tag')
                replacements.append(dict(first=expected, frames=lost, hostUs=host,
                                         sample=last_end))
                if measure_span:
                    # hostUs 保留恢复所在块的原始时间。另记缺失内容的半开区间。
                    if gap_start >= run_start:
                        raise ValueError('Invalid gap host clock')
                    replacements[-1]['hostSpanUs'] = [gap_start, run_start]
                expected = source
            if measure_span:
                gap_start = host_end = host + round((offset+length) * 1000000 / 48000)
            if last_end is not None and sample != last_end:
                zeros = captured + offset - last_capture
                changes[source] = dict(frame=source, zeros=zeros, unobserved=sample-last_end-zeros)
            starts.append(source)
            samples.append(sample)
            expected += length
            cursor = offset + length
            last_end, last_capture = when + cursor, captured + cursor
        previous_sample = when + size
        captured += size
    if not expected or expected * 1000000 != duration_us * 48000:
        raise ValueError('Incomplete node content')

    def sample_at(frame):
        if frame < prefix or any(r['first'] <= frame < r['first']+r['frames'] for r in replacements):
            raise ValueError('Missing node boundary tag')
        i = bisect_right(starts, frame)-1
        return samples[i] + frame-starts[i]

    positions = set()
    for gap in details:
        # 对齐最后一帧与下一帧，不用回调到达时间推算节点上插入的帧数。
        frame = (gap['positionUs'] * 48000 + 999999) // 1000000
        if not 0 < frame < expected:
            raise ValueError('Invalid node boundary')
        positions.add(frame)
        before = sample_at(frame-1)
        info = gap['node'] = dict(endSample=before, nextSample=sample_at(frame),
                                  zeros=changes.get(frame, {}).get('zeros', 0),
                                  unobserved=changes.get(frame, {}).get('unobserved', 0))
        previous = gap['previousPlayingPositionUs']
        if previous:
            prev_frame = (previous*48000+999999)//1000000
            info['boundarySpacingFrames'] = before-sample_at(prev_frame-1)
    return dict(buffers=blocks, missingHost=missing_host, frames=expected,
                zeroFrames=sum(c['zeros'] for c in changes.values()),
                unobservedFrames=sum(c['unobserved'] for c in changes.values()),
                changes=len(changes), outsideGaps=[c for pos, c in changes.items() if pos not in positions],
                continuous=not changes and not prefix,
                **(dict(missingPrefixFrames=prefix) if prefix else {}),
                **(dict(contentSpanUs=[host_start, host_end]) if measure_span else {}),
                **(dict(replacements=replacements) if replacements else {}),
                **(dict(taggedFrames=expected-prefix-sum(r['frames'] for r in replacements))
                   if prefix or replacements else {}))


def loss_handoff(lines, losses):
    """Bound submission of replaced source frames using already validated contiguous traces."""
    from bisect import bisect_right

    decoded_ends, reads, codecs = [], [], []
    render_ends, schedules, callbacks = [], [], []
    for line in lines:
        if line.startswith('PCM_BLOCK '):
            _, codec, _, length, _, _, read = line.split()
            decoded_ends.append((decoded_ends[-1] if decoded_ends else 0) + int(length)//2)
            reads.append(int(read))
            codecs.append(codec)
        elif line.startswith('PCM_RENDER '):
            _, first, frames, scheduled, callback, _, _ = line.split()
            render_ends.append(int(first) + int(frames))
            schedules.append(int(scheduled))
            callbacks.append(int(callback))
    rows = []
    for loss in losses:
        first = loss['first']
        last = first + loss['frames'] - 1
        left, right = (bisect_right(render_ends, f) for f in (first, last))
        begin, end = (bisect_right(decoded_ends, f) for f in (first, last))
        if first < 0 or last < first or end >= len(reads) or right >= len(schedules):
            raise ValueError('Loss outside decoded or rendered content')
        # 最后一个覆盖块的 scheduleBuffer 必须在同一串行队列下一次调用前返回。
        # 对首块和末块不借用不存在的邻接时钟。
        previous = callbacks[left-1] if left else None
        bound = schedules[right+1] if right+1 < len(schedules) else None
        rows.append(dict(first=first, frames=loss['frames'], codecs=sorted(set(codecs[begin:end+1])),
                         decodedBlocks=end-begin+1, scheduledBuffers=right-left+1,
                         lastReadEntryUs=reads[end], lastScheduleEntryUs=schedules[right],
                         returnByUs=bound, previousCallbackUs=previous,
                         minLeadUs=previous-bound if previous is not None and bound is not None else None))
    return rows


def render_timing(lines, duration_us, details):
    """Join dataRendered callbacks to native positions by the submitted frame ranges."""
    ends = {}
    expected = last_schedule = last_callback = last_finish = 0
    max_wait = max_pump = pairs = close_callbacks = close_dequeues = 0
    longest = None
    for line in lines:
        if not line.startswith('PCM_RENDER '):
            continue
        first, frames, scheduled, callback, queued, finish = map(int, line.split()[1:])
        if (first != expected or frames <= 0 or not 0 < scheduled <= callback <= queued <= finish
                or scheduled < last_schedule or callback < last_callback or queued < last_finish):
            raise ValueError('Invalid render range or callback clock')
        expected += frames
        pos = expected * 1000000 // 48000
        if last_finish:
            pairs += 1
            # 相邻回调对应相邻块的结束。扣除后一块的内容时长，
            # 仅用于定位调度异常，不把回调抖动直接换算成丢帧。
            interval = callback - last_callback
            excess = interval - round(frames * 1000000 / 48000)
            if longest is None or excess > longest['excessUs']:
                longest = dict(first=first, frames=frames, intervalUs=interval, excessUs=excess)
            close_callbacks += interval < 1000
            close_dequeues += queued - last_queue < 1000
        ends[pos] = (scheduled, callback, queued, finish)
        max_wait = max(max_wait, queued-callback)
        max_pump = max(max_pump, finish-queued)
        last_schedule, last_callback, last_queue, last_finish = scheduled, callback, queued, finish
    if not ends or expected * 1000000 != duration_us * 48000:
        raise ValueError('Incomplete render trace')
    for gap in details:
        at = gap['epochUs']
        if gap['positionUs'] not in ends:
            raise ValueError('Empty cursor missing from render trace')
        scheduled, callback, queued, finish = ends[gap['positionUs']]
        if at < queued:
            raise ValueError('Empty cursor before render queue')
        row = gap['render'] = dict(callbackToQueueUs=queued-callback, queueToEmptyUs=at-queued,
                                  duringPump=at <= finish, scheduledToCallbackUs=callback-scheduled)
        previous = gap['previousPlayingPositionUs']
        # 起播位置 0 没有前一个渲染回调。无法对齐的通知不用于推算回调间隔。
        if not previous or gap.get('previousNativeToEmptyUs') is None:
            continue
        if previous not in ends or previous >= gap['positionUs']:
            raise ValueError('Previous boundary missing from render trace')
        _, prev_callback, prev_queue, prev_finish = ends[previous]
        observed = at-gap['previousNativeToEmptyUs']
        if observed < prev_queue:
            raise ValueError('Boundary before render queue')
        row.update(callbackSpacingUs=callback-prev_callback, queueSpacingUs=queued-prev_queue,
                   previousCallbackToQueueUs=prev_queue-prev_callback,
                   previousQueueToBoundaryUs=observed-prev_queue,
                   previousDuringPump=observed <= prev_finish,
                   scheduledBeforePreviousCallbackUs=prev_callback-scheduled)
    return dict(buffers=len(ends), adjacentPairs=pairs, callbacksUnder1ms=close_callbacks,
                maxCallbackExcess=longest,
                dequeuesUnder1ms=close_dequeues, maxCallbackToQueueUs=max_wait, maxPumpUs=max_pump)


def timed_writes(lines):
    # PCM_SLOW 附带被计时的原始行，按完整行核对，避免把同一状态的两条快照混为一条。
    rows = []
    originals = set(lines)
    for line in lines:
        if not line.startswith('PCM_SLOW '):
            continue
        _, begin, end, source = line.split(maxsplit=3)
        begin, end = int(begin), int(end)
        kind = source.split()[0]
        if (source not in originals or kind not in
                ('PCM_TIMING', 'PCM_SEND', 'PCM_ADMIT', 'PCM_DELAY', 'PCM_CPU', 'PCM_BLOCK', 'PCM_ACK', 'PCM_NEXT', 'PCM_RENDER', 'PCM_OPEN', 'PCM_INIT')
                or begin <= 0 or end - begin < 1000):
            raise ValueError('Invalid timed log write')
        rows.append((begin, end, source))
    return rows


def slow_writes(lines, details):
    rows = timed_writes(lines)
    if not rows:
        return {}
    for gap in details:
        at = gap['epochUs']
        gap['writesAtEmpty'] = [dict(source=source.split()[0], startUs=a-at, endUs=b-at)
                                for a, b, source in rows if a <= at < b]
    return dict(slowWrites=len(rows), maxWriteUs=max(b-a for a, b, _ in rows))


def delivery_timing(events, lines, details):
    '''Pair one output's snapshots in channel order, even across repeated positions.'''
    sends = [line.split() for line in lines if line.startswith('PCM_SEND ')]
    received = [row for row in events if row['phase'] == 'delivery']
    if not received or len(sends) != len(received):
        raise ValueError('Incomplete snapshot delivery')
    intervals = []
    last_send = last_receive = last_listen = 0
    for (_, state, pos, start, end), row in zip(sends, received):
        start, end = int(start), int(end)
        receive, returned, listen = (row[k] for k in ('receivedUs', 'returnedUs', 'listenUs'))
        # sink 返回和 Dart 收到消息可能重叠，不能强行要求前者更早。
        if (state != row['state'] or int(pos) != row['positionUs']
                or not 0 < start <= end or start < last_send
                or not start <= receive <= returned <= listen
                or receive < last_receive or listen < last_listen):
            raise ValueError('Mismatched snapshot or reversed delivery clock')
        intervals.append(dict(sinkUs=end-start, sendToReceiveUs=receive-start,
                              handlerUs=returned-receive, toListenerUs=listen-returned))
        last_send, last_receive, last_listen = end, returned, listen
    # gap 在当前 buffering 的 delivery 之前同步记录，取它紧邻的上一条快照。
    count = index = 0
    for row in events:
        if row['phase'] == 'delivery':
            index += 1
        if row['phase'] != 'gap':
            continue
        if not 0 < index < len(received) or count >= len(details):
            raise ValueError('Missing delivery around empty cursor')
        prev, current = received[index-1:index+1]
        gap = details[count]
        count += 1
        if (current['state'] != 'buffering' or current['positionUs'] != gap['positionUs']
                or prev['positionUs'] != row['previousPositionUs']
                or not prev['listenUs'] <= row['previousEpochUs'] <= current['listenUs'] <= row['epochUs']):
            raise ValueError('Invalid delivery around empty cursor')
        if gap['previousMainToDartUs'] is None or prev['state'] != 'playing':
            continue
        main = row['previousEpochUs'] - gap['previousMainToDartUs']
        sent = int(sends[index-1][3])
        if sent < main:
            raise ValueError('Send before main timing observation')
        gap['previousDelivery'] = dict(**intervals[index-1], mainToSendUs=sent-main,
                                       listenerToObservationUs=row['previousEpochUs']-prev['listenUs'])
    if count != len(details):
        raise ValueError('Incomplete delivery gap list')
    result = dict(snapshots=len(received),
                  maxima={key: max(row[key] for row in intervals) for key in intervals[0]})
    if events[0].get('mode') == 'decoded':
        result['boundaries'] = mixed_boundaries(events, lines, received, sends, intervals, details)
    return result


def mixed_boundaries(events, lines, received, sends, intervals, details):
    # 两段准入。第 n 段结束才给第 n+2 段让位。普通进度可能夹在段末与耗尽之间。
    segment = events[0]['segmentUs']
    inputs = [row for row in events if row['phase'] == 'input']
    if len(inputs) != events[0]['batches'] or segment != 384000:
        raise ValueError('Incomplete mixed delivery inputs')
    native = {}
    for line in lines:
        if line.startswith(('PCM_TIMING playing ', 'PCM_TIMING buffering ')):
            _, state, pos, observed, main, *_ = line.split()
            native.setdefault(int(pos), (state, int(observed), int(main)))
    snapshots = {}
    for i, row in enumerate(received):
        # 耗尽时首次到达该位置的是 buffering，恢复后才会同位置重发 playing。
        if row['state'] in ('playing', 'buffering'):
            snapshots.setdefault(row['positionUs'], i)
    # 段内耗尽时，后继请求并非当前段缺失的那一块。保留段号区分两者。
    by_boundary = {}
    for gap in details:
        n = (gap['positionUs'] - 1) // segment
        by_boundary.setdefault(n, []).append(gap)
    windows = observed_stalls(events) or []
    stages, outside, slow = [], [], []
    for n, request in enumerate(inputs[2:], 1):
        pos = n * segment
        if request['segment'] != n+2 or pos not in snapshots or pos not in native:
            raise ValueError('Missing mixed playback boundary')
        i = snapshots[pos]
        state, observed, main = native[pos]
        sent = int(sends[i][3])
        listen = received[i]['listenUs']
        if (state != received[i]['state'] or not 0 < observed <= main <= sent
                or request['requestUs'] < received[i]['receivedUs']):
            raise ValueError('Invalid mixed boundary clock')
        row = dict(nativeToMainUs=main-observed, mainToSendUs=sent-main, **intervals[i],
                   nativeToListenerUs=listen-observed, nativeToSubmitUs=request['submitUs']-observed,
                   listenerToRequestUs=request['requestUs']-listen,
                   requestToAllocationUs=request['allocationUs']-request['requestUs'],
                   allocationToSubmitUs=request['submitUs']-request['allocationUs'])
        stages.append(row)
        # 只按本进程实测停顿标记交叠，不扣减注入时间或把无交叠当作无影响。
        overlap = sum(max(0, min(request['submitUs'], w['endUs']) - max(observed, w['startUs']))
                      for w in windows)
        if not overlap:
            outside.append(row)
        if row['nativeToSubmitUs'] >= 20000:
            slow.append(dict(segment=n, observedUs=observed, stallOverlapUs=overlap, **row))
        for gap in by_boundary.get(n, []):
            gap['boundaryDelivery'] = dict(segment=n, requestedSegment=n+2, **row,
                listenerRelativeUs=listen-gap['epochUs'],
                requestRelativeUs=request['requestUs']-gap['epochUs'],
                submitRelativeUs=request['submitUs']-gap['epochUs'])
    def maxima(group):
        return {k: max(s[k] for s in group) for k in stages[0]} if group else {}

    return dict(count=len(stages), maxima=maxima(stages), slow=slow,
                outsideCount=len(outside), outsideMaxima=maxima(outside))


def overload_events(lines):
    # 通知与节点回采分别计数，不用通知推算损失量。相同微秒可收到多次通知。
    rows = [l.split() for l in lines if l.startswith('PCM_OVERLOAD_')]
    if not rows:
        return None
    if (len(rows) != 2 or rows[0] != ['PCM_OVERLOAD_START', '0']
            or len(rows[1]) < 3 or rows[1][:2] != ['PCM_OVERLOAD_END', '0']):
        raise ValueError('Invalid overload listener lifetime')
    count, *times = map(int, rows[1][2:])
    if count != len(times) or count > 128 or times != sorted(times) or any(t <= 0 for t in times):
        raise ValueError('Incomplete overload timestamps')
    return times


def correlate(events, lines):
    if not events or events[0].get('phase') != 'start':
        raise ValueError('Missing playback start')
    start = events[0]
    duration_us = start['segmentUs'] * start['batches']
    drained, = [event for event in events if event['phase'] == 'drained']
    if (drained['positionUs'] != duration_us or drained['completed'] != start['requests']
            or drained['backwards'] or drained['opens'] != 1
            or not any(row['phase'] == 'finished' for row in events)):
        raise ValueError('Incomplete run or non-continuous output clock')
    short = start['mode'] in ('pcm', 'oggOpus') and start['segmentUs'] in (12000, 24000, 48000, 96000)
    if (not short and start['mode'] != 'decoded') or 'epochUs' not in drained:
        raise ValueError('Expected instrumented sequence')
    if short and (drained['marks'] != start['requests'] or drained['decoders'] != (
            start['requests'] if start['mode'] == 'oggOpus' else 0)):
        raise ValueError('Short sequence lost marks or decoders')
    gaps = [row for row in events if row['phase'] == 'gap']
    stalls = [row for row in events if row['phase'] == 'stall']
    transitions = []
    repeated_empty = 0
    encodes = []
    deliveries = []
    for line in lines:
        if line.startswith('WINDOW_ENCODE '):
            begin, end, *delivery = map(int, line.split()[1:])
            if delivery:
                if len(delivery) != 1 or delivery[0] < end:
                    raise ValueError('Invalid window delivery clock')
                deliveries.append([end, delivery[0]])
            if not 0 < begin <= end:
                raise ValueError('Invalid window encoding clock')
            encodes.append([begin, end])
        if line.startswith('PCM_TIMING '):
            _, state, *values = line.split()
            position, observed, main, admitted, replied = map(int, values)
            # 迟到的边界标记会重发同位置 buffering。与 Dart 一样，恢复前只计首次。
            if state == 'buffering' and transitions and transitions[-1][:2] == (state, position):
                if not transitions[-1][2] <= observed <= main or main < transitions[-1][3]:
                    raise ValueError('Invalid repeated buffering clock')
                repeated_empty += 1
                continue
            transitions.append((state, position, observed, main, admitted, replied))
    if not transitions or not any(row[0] == 'playing' for row in transitions):
        raise ValueError('Missing native timing data')
    empty = [i for i, row in enumerate(transitions)
             if row[0] == 'buffering' and 0 < row[1] < duration_us]
    if len(empty) != len(gaps) or len(gaps) != drained['gaps']:
        raise ValueError('Native and Dart gap counts disagree')
    details = []
    for i, event in zip(empty, gaps):
        _, position, observed, main, admitted, replied = transitions[i]
        if i + 1 == len(transitions):
            raise ValueError(f'Missing recovery at {position}')
        recovery = transitions[i + 1]
        if (position != event['positionUs'] or recovery[:2] != ('playing', position)
                or not 0 < admitted <= observed <= main <= event['epochUs']
                or not 0 < replied <= main or recovery[2] < observed):
            raise ValueError(f'Unmatched transition or inconsistent clock at {position}')
        # 这些是各层最后一次观测。跨层未凭写入编号配对，不推断某一次写入耗时。
        previous = transitions[i - 1] if i else None
        details.append({
            'positionUs': position,
            'previousPlayingPositionUs': previous[1] if previous and previous[0] == 'playing' else None,
            'previousPlayingMainToEmptyUs': observed - previous[3]
            if previous and previous[0] == 'playing' else None,
            'epochUs': observed,
            'withinSegmentUs': position % start['segmentUs'],
            'duringPlannedStall': any(s['epochUs'] <= observed <
                                      s['epochUs'] + start['stallMs'] * 1000 for s in stalls),
            'lastAdmissionToEmptyUs': observed - admitted,
            'emptyToMainUs': main - observed,
            'mainToDartUs': event['epochUs'] - main,
            'emptyToPlayingUs': recovery[2] - observed,
            'lastReplyRelativeToEmptyUs': replied - observed,
            'lastAckRelativeToEmptyUs': event['lastAckUs'] - observed if event['lastAckUs'] else None,
            'lastBlockRelativeToEmptyUs': event['lastBlockUs'] - observed if event['lastBlockUs'] else None,
            'pendingBlocks': event['pendingBlocks'],
            'tickAgeUs': event['tickAgeUs'],
            'lastDelayUs': event['lastDelayUs'],
            'delayEndRelativeToEmptyUs': event['delayedAtUs'] - observed
            if event['delayedAtUs'] else None,
        })
        if short or start.get('deliveryTiming'):
            before = event['previousEpochUs']
            if not (0 < before <= event['epochUs'] and 0 <= event['previousPositionUs'] <= position):
                raise ValueError('Invalid previous Dart delivery')
            # 先用位置确认两个层次看到同一前段边界。Dart 可能在耗尽后才收到它。
            matched = (previous and previous[0] == 'playing' and
                       previous[1] == event['previousPositionUs'] and previous[3] <= before)
            details[-1].update(
                previousDartToEmptyUs=observed-before,
                previousBufferedUs=event['previousBufferedUs'],
                previousNativeToEmptyUs=observed-previous[2] if matched else None,
                previousNativeToMainUs=previous[3]-previous[2] if matched else None,
                previousMainToDartUs=before-previous[3] if matched else None,
                waitingAtDelivery=event['waitingForDecoder'])
    report = {'batches': start['batches'], 'stallMs': start['stallMs'],
            'gaps': len(gaps), 'details': details,
              'playbackFailed': any(e['phase'] == 'failed' for e in events)}
    overloads = overload_events(lines)
    if overloads is not None:
        report['overloadHostUs'] = overloads
    if start.get('renderTiming'):
        if not short and (start['segmentUs'] != 384000 or not any(
                line.startswith('PCM_BLOCK ') for line in lines)):
            raise ValueError('Expected mixed decoder block trace')
        report['render'] = render_timing(lines, duration_us, details)
    if start.get('nodeClock'):
        if not start.get('renderTiming'):
            raise ValueError('Node clock requires render trace')
        # 旧存档没有 tapMode，仍必须完整验证帧标记。对照组只报告采集状态。
        mode = start.get('tapMode', 'full')
        if 'tapMode' in start:
            row, = [line for line in lines if line.startswith('PCM_TAP ')]
            _, native, raw_count = row.split()
            count = int(raw_count)
            if native != mode or mode not in ('full', 'off', 'count'):
                raise ValueError('Tap mode mismatch')
            if count < 0 or (mode == 'off') != (count == 0):
                raise ValueError('Invalid tap callback count')
            report['tap'] = dict(mode=mode, callbacks=count)
        if mode == 'full':
            report['node'] = node_clock(lines, duration_us, details, measure_span=start.get('fineTiming'))
            if 'tap' in report and report['node']['buffers'] != count:
                raise ValueError('Missing tap buffers')
        elif any(line.startswith('PCM_NODE') for line in lines):
            raise ValueError('Unexpected frame capture in control')
    if start.get('deliveryTiming'):
        report['delivery'] = delivery_timing(events, lines, details)
        report['delivery'].update(slow_writes(lines, details))
    if encodes:
        report['windowEncodeUs'] = encodes
        for gap in details:
            at = gap['epochUs']
            gap['windowAtEmptyUs'] = [[a-at, b-at] for a, b in encodes if a <= at < b]
    if deliveries:
        report['windowDeliveryUs'] = deliveries
        for gap in details:
            at = gap['epochUs']
            gap['windowPendingAtEmptyUs'] = [[a-at, b-at] for a, b in deliveries if a <= at < b]
    if 'busyStall' in start:
        report['mainCpu'] = main_cpu(lines, paging=start.get('taskPaging', False))
    windows = observed_stalls(events)
    short_blocks = start.get('shortBlocks', False)
    inputs = [r for r in events if r['phase'] == 'input']
    mixed_delivery = not short and start.get('deliveryTiming')
    if mixed_delivery or inputs or start.get('inputTiming'):
        if not (short_blocks or mixed_delivery) or not start.get('inputTiming') or not inputs:
            raise ValueError('Missing or unexpected input timing')
    if mixed_delivery or short_blocks or any(line.startswith(('PCM_BLOCK ', 'PCM_ADMIT ')) for line in lines):
        valid = (short and start['mode'] == 'oggOpus') if short_blocks else (
            not short and start['segmentUs'] == 384000)
        if (not valid or start['requests'] != start['batches']
                or drained['marks'] != start['requests'] or drained['decoders'] != start['requests']):
            raise ValueError('Unexpected block timing configuration')
        if stalls and windows is None:
            raise ValueError('Block trace requires wake times for injected stalls')
        report.update(correlate_blocks(lines, start['batches'], details, windows or (),
                                       short_us=start['segmentUs'] if short_blocks else None,
                                       inputs=inputs or None))
        node = report.get('node', {})
        losses = node.get('replacements', [])
        if 'missingPrefixFrames' in node:
            losses = [dict(first=0, frames=node['missingPrefixFrames']), *losses]
        if losses:
            report['lossHandoff'] = loss_handoff(lines, losses)
    if start.get('handoffTiming'):
        if not mixed_delivery or not report.get('blocks'):
            raise ValueError('Expected mixed block delivery timing')
        replies = dart_replies(events)
        report['blockHandoff'] = block_handoff(lines, report['longReadIntervals'], dart=replies)
        if start.get('stallAfterReply'):
            spans = observed_stalls(events) or []
            segment = 0
            target = None
            for row in replies or []:
                if not row['offset']:
                    segment += 1
                if segment == 5 and row['offset'] + row['length'] == 18432:
                    target = row
            if (not target or len(spans) != 1 or target['receivedUs'] > spans[0]['startUs']
                    or spans[0]['endUs'] > target['acceptUs']):
                raise ValueError('Stall outside the target Dart handoff')
    elif any(line.startswith(('PCM_ACK ', 'PCM_NEXT ')) for line in lines):
        raise ValueError('Unexpected handoff timing')
    if start.get('fineTiming'):
        if [l for l in lines if l.startswith('PCM_PROBE ')] != ['PCM_PROBE 10 20000']:
            raise ValueError('Missing fine timer settings')
        spans = {'main': [], 'pcm': []}
        for line in lines:
            if line.startswith('PCM_DELAY '):
                _, source, begin, end = line.split()
                if source not in spans or int(end)-int(begin) < 20000:
                    raise ValueError('Invalid fine timer interval')
                spans[source].append([int(begin), int(end)])
        report['fineDelays'] = spans
    if start.get('openingTiming'):
        report['opening'] = opening_timing(inputs, lines, details)
    if start.get('workerTiming'):
        if not start.get('openingTiming'):
            raise ValueError('Worker trace requires opening trace')
        report['worker'] = worker_timing(inputs, lines, details)
    if repeated_empty:
        report['repeatedBuffering'] = repeated_empty
    if short:
        report['admissions'] = short_admissions(transitions, start['segmentUs'])
    if windows is not None:
        report['observedStalls'] = windows
        for gap in details:
            gap['duringObservedStall'] = any(w['startUs'] <= gap['epochUs'] < w['endUs'] for w in windows)
    if start.get('trigger') in ('lead', 'adts', 'paired'):
        report.update(trigger=start['trigger'], trials=handoff_trials(events, lines, details))
    elif 'trigger' in start:
        report.update(trigger=start['trigger'], trials=fixed_windows(events, details))
    return report


def read_trace(directory):
    def read(name):
        path = directory / name
        if path.exists():
            return path.read_text().splitlines()
        with gzip.open(directory / (name + '.gz'), 'rt') as source:
            return source.read().splitlines()

    return list(map(json.loads, read('playback.jsonl'))), read('stderr.log')


if __name__ == '__main__':
    records, lines = read_trace(Path(sys.argv[1]))
    report = correlate(records, lines)
    print(json.dumps(report, indent=2))
    if report['gaps'] or report['playbackFailed'] or not report.get('node', {}).get('continuous', True):
        sys.exit('Playback failed. Timing statistics are diagnostic only.')
