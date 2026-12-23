"""Run the registered Linux plugin with private sinks and independent PCM references."""
import itertools
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

from linux_wave import private_server, recording, ROOT
from pulse_client_sequence import reference, save_failure


def fixtures(tmp):
    for n in (1, 1151, 2305, 20544):
        (tmp/f'{n}.pcm').write_bytes(random.Random(n).randbytes(n*4))
    for distance in (1, 12, 24):
        pcm = bytearray(3456 * 4)
        pcm[:4] = pcm[(3456-distance)*4:(3457-distance)*4] = b'\xff\x7f\x00\x80'
        (tmp/f'tail{distance}.pcm').write_bytes(pcm)
    for ext, args in [('mp3',['-c:a','libmp3lame','-write_xing','0','-id3v2_version','0']),
                      ('aac',['-c:a','aac','-f','adts']), ('ogg',['-c:a','libopus'])]:
        subprocess.run(['ffmpeg','-loglevel','error','-f','s16le','-ac','2','-ar','48000',
                        '-i',tmp/'20544.pcm',*args,tmp/f'a.{ext}'],check=True)


def runner(env, libdir):
    sdk = Path(env['FLUTTER_ROOT'])/'bin/cache'
    return [sdk/'dart-sdk/bin/dart', sdk/'flutter_tools.snapshot', 'test', '--no-pub',
               '-r','expanded',f'--dart-define=STREAM_AUDIO_DESKTOP_TEST_LIBRARY={libdir}/libdesktop_sequence.dylib',
               'tool/linux_output_test.dart']


def extra_silence(captured, expected):
    """仅作诊断。优先匹配参考中的全零帧，连续静音的额外长度记在其末端。"""
    if len(captured) % 4 or len(expected) % 4:
        raise ValueError('Partial stereo frame')
    gaps = []
    cursor = 0
    for i in range(0, len(captured), 4):
        frame = captured[i:i+4]
        if frame == expected[cursor:cursor+4]:
            cursor += 4
        elif not any(frame):
            if not gaps or sum(gaps[-1]) != i//4:
                gaps.append([i//4, 0])
            gaps[-1][1] += 1
        else:
            return None
    return gaps if cursor == len(expected) else None


def queue_diagnostic(raw, offset, expected):
    # 尾部的固有零帧不能计入采集保护区，也不能被当作内部插入。
    if offset < 0:
        return None, 0
    def last(pcm):
        return next((i+4 for i in range(len(pcm)-4, -1, -4) if any(pcm[i:i+4])), 0)
    end = last(raw) + len(expected) - last(expected)
    return extra_silence(raw[offset:end], expected), (len(raw)-end)//4


def tail_gap(gaps, split):
    # 回采位置含此前插入的静音，提交位置不含。不能用 split 直接索引回采。
    if gaps is None:
        return None
    skipped = 0
    for offset, length in gaps:
        if offset - skipped == split:
            return length
        skipped += length
    return 0


def source_budget(events, blocks, capacity, spread):
    """48 kHz 独立解码混排。只把时间误差范围外已确认的输入计入下限。"""
    total = sum(b[1] for b in blocks)
    if not events or events[-1][18] != total or events[-1][4] != (total*147+159)//160:
        raise ValueError('Missing source or final credit')
    accepted = index = submitted = credit = 0
    receipts = sorted((b[3], b[1]) for b in blocks)
    samples = []
    for row in events:
        while index < len(receipts) and receipts[index][0] + spread < row[1]:
            accepted += receipts[index][1]
            index += 1
        current = row[18]
        played = min(total, row[4]*160//147)
        if not submitted <= current <= total or not credit <= played <= current:
            raise ValueError('Invalid source cursor')
        submitted, credit = current, played
        scheduled = current - played
        held = max(0, accepted - current)
        if scheduled + held > capacity:
            raise ValueError('Source capacity exceeded')
        samples.append([row[1], current, played, scheduled, held])
    return samples


def ending_times(blocks, starts, markers, ends, last_write, spread):
    if len(ends) != 1 or not markers or max(b[0] for b in blocks) != len(markers):
        raise ValueError('Missing boundary or duplicate EOF')
    acknowledgements = [max(b[3] for b in blocks if b[0] == i)
                        for i in range(1, len(markers)+1)]
    if len(starts) != len(markers) or any(
            not ack <= start <= mark or (i and start < markers[i-1])
            for i, (ack, start, mark) in enumerate(zip(acknowledgements, starts, markers))):
        raise ValueError('Missing or unordered mark start')
    seals = [m-a for m,a in zip(markers, acknowledgements)]
    if ends[0] < markers[-1] or last_write+spread < ends[0]:
        raise ValueError('Invalid sequence timing')
    return dict(markAfterAckUs=seals,
                beforeMarkUs=[s-a for s,a in zip(starts, acknowledgements)],
                markCallUs=[m-s for m,s in zip(markers, starts)],
                endAfterMarkUs=ends[0]-markers[-1],
                writeAfterEndUs=last_write-ends[0])


def handoffs(events, frames, marks, spread, blocks, submissions=None, capacity=None):
    # 以源帧确定含下一段的首次提交，目标帧可能仍含滤波器滞留的上段尾音。
    writes = [e for e in events if e[0] == 'W']
    result = []
    arrivals = {}
    for decoder, _, begin, _ in blocks:
        arrivals[decoder] = min(begin, arrivals.get(decoder, begin))
    if set(arrivals) != set(range(1, len(frames)+1)) or len(marks) != len(frames):
        raise ValueError('Missing decoder or mark')
    if submissions is not None:
        if len(submissions) != len(frames) or not capacity:
            raise ValueError('Missing first submission or capacity')
        for i, submitted in enumerate(submissions, 1):
            ack = min(b[3] for b in blocks if b[0] == i)
            if not arrivals[i] <= submitted <= ack or (i > 1 and submitted < marks[i-2]):
                raise ValueError('Unordered first submission')
    for decoder, boundary in enumerate(itertools.accumulate(frames[:-1]), 2):
        mark = marks[decoder-2]
        index = next((i for i,w in enumerate(writes) if w[18] > boundary), None)
        if index is None or writes[index][1] + spread < mark:
            raise ValueError('Missing or premature successor write')
        previous = writes[index-1] if index else None
        arrival = arrivals[decoder]
        start = writes[index][1]
        if start + spread < arrival:
            raise ValueError('Write predates decoded block')
        # 同连接服务时钟可能在下一次写入后才采样，不能用它推断交接前余量。
        sample = None
        if (previous and previous[1] <= previous[13] <= min(previous[12], start)
                and previous[16] == 1 and 0 <= previous[14] <= previous[3]):
            sample = dict(remainingFrames=previous[3]-previous[14],
                          untilWriteUs=start-previous[13])
        result.append(dict(sourceFrame=boundary, afterMarkUs=start-mark,
                           firstBlockBeforeMarkUs=mark-arrival,
                           afterReadyUs=start-max(mark, arrival), service=sample,
                           previousTarget=previous[3] if previous else 0,
                           betweenUs=writes[index][1]-previous[2] if previous else None))
        if submissions is not None:
            submit = submissions[decoder-1]
            if start + spread < submit:
                raise ValueError('Write predates submission')
            # 仅计算提交前已确定归还的源帧，前段留在软件队列的字节同样占用容量。
            prior = [e for e in events if e[0]=='C' and e[2]+spread < submit]
            credit = prior[-1][4]*160//147 if prior else 0
            collects = [e for e in events if e[0]=='C' and submit+spread < e[1] <= start]
            result[-1].update(readyToSubmitUs=submit-max(mark, arrival),
                              submitToWriteUs=start-submit,
                              freeAtSubmitMin=max(0, capacity-boundary+credit),
                              collectsAfterSubmit=len(collects),
                              firstCollectUs=collects[0][1]-submit if collects else None,
                              lastCollectToWriteUs=start-collects[-1][2] if collects else None)
    return result


def drain_timing(needs, frames, start, mark, end):
    # 只认最后一个绝对字节边界，前段通知和重复进度不能缩短测得的等待。
    boundaries = {n*4 for n in itertools.accumulate(frames)}
    if any(n not in boundaries or buffered < 0 for n, _, buffered in needs):
        raise ValueError('Invalid drain boundary or buffer')
    final = [row for row in needs if row[0] == sum(frames)*4]
    if not final or not start <= final[0][1] <= end:
        raise ValueError('Missing or unordered final drain notification')
    _, received, buffered = final[0]
    return dict(needAfterMarkUs=received-mark, endAfterReadyUs=end-max(mark, received),
                bufferedAtNeedUs=buffered, finalNeeds=len(final))


def readable_times(lines, sockets, origin):
    # 可读位置越过包末才证明整包已到。仅保留包头之前的证据。
    from bisect import bisect_left
    ends, times, starts = [], [], []
    cursor = None
    previous = 0
    index = 0
    for line in lines:
        kind, stamp, size = line.split()
        if kind == 'I':
            if cursor is not None or (times and int(stamp)-origin < times[-1]):
                raise ValueError('Invalid readiness start')
            cursor = int(size)
            starts.append(int(stamp)-origin)
        elif kind == 'V':
            end = int(size)
            if cursor is None or end < cursor or int(stamp)-origin < starts[-1]:
                raise ValueError('Invalid readiness result')
            cursor = None
            if ends and end < ends[-1]:
                raise ValueError('Socket frontier moved backwards')
            ends.append(end)
            times.append(int(stamp)-origin)
        elif kind == 'P':
            end = int(size)
            if index >= len(sockets) or end <= previous + sockets[index]['bytes']:
                raise ValueError('Invalid socket frame position')
            block = sockets[index]
            pos = bisect_left(ends, end)
            if pos:
                # 在 ioctl 前取时，给出整包尚未到达的保守下界。
                block['incompleteUs'] = starts[pos-1]
                block['missingBytes'] = end-ends[pos-1]
            if pos < len(ends):
                if times[pos] > block['headerUs']:
                    raise ValueError('Readiness sample after header')
                block['readyBeforeHeaderUs'] = block['headerUs']-times[pos]
            previous = end
            index += 1
    if cursor is not None or index != len(sockets):
        raise ValueError('Missing socket frame position')


def sampled_readiness(samples, lines, sockets, origin):
    # 偏移与可读量来自两个时刻。下限可能回退，只用已证实的最大位置。
    from bisect import bisect_left
    bounds, times = [], []
    for row in samples:
        _, begin, lower, end = row.split()
        begin, end, lower = int(begin)-origin, int(end)-origin, int(lower)
        if lower < 0 or end < begin or (times and begin < times[-1]):
            raise ValueError('Invalid socket sampling window')
        bounds.append(max(bounds[-1], lower) if bounds else lower)
        times.append(end)
    positions = [int(row.split()[2]) for row in lines if row.startswith('P ')]
    if len(positions) != len(sockets):
        raise ValueError('Missing audio packet offsets')
    for position, block in zip(positions, sockets):
        i = bisect_left(bounds, position)
        # 跨过包头回调才结束的查询不能作为回调前整包已到的证据。
        if i < len(times) and times[i] < block['headerUs']:
            block['sampledReadyUs'] = block['headerUs']-times[i]


def socket_times(lines, origin):
    # H 是包头完成，A 是当时内核可读字节数，B/E 是首次读取至完整负载。
    # A 包含后续包，不能据此将未来数据计入本包。
    result = []
    pending = []
    previous = None
    order = ''
    for line in lines:
        kind, stamp, size = line.split()
        if kind not in ('H', 'A', 'X', 'B', 'E', 'R'):
            continue
        stamp, size = int(stamp)-origin, int(size)
        if size < 0 or (previous is not None and stamp < previous):
            raise ValueError('Invalid socket sample')
        previous = stamp
        order += kind
        if not ('HABER'.startswith(order) or 'HAXBER'.startswith(order)):
            raise ValueError('Unexpected socket event')
        pending.append((stamp, size))
        if kind == 'R':
            (header, length), (sample, available) = pending[:2]
            (begin, requested), (end, actual) = pending[-3:-1]
            if not length or not length == requested == actual == size or size % 4:
                raise ValueError('Incomplete socket payload')
            result.append(dict(headerUs=header, availableUs=sample, availableBytes=available,
                               bytes=length, readStartUs=begin, readEndUs=end,
                               waitUs=begin-sample, readUs=end-begin, injected=order == 'HAXBER'))
            pending = []
            order = ''
    if pending or not result:
        raise ValueError('Missing socket events')
    return result


def dispatch_trace(lines, origin):
    # 只分析最后一个音频块交付之前的主线程事件。关闭命令可在自身返回前写出文件。
    last = max((i for i, row in enumerate(lines) if row.startswith('R ')), default=-1)
    if last < 0:
        raise ValueError('Missing playback data')
    samples, controls = [], []
    start = None
    for row in lines[:last+1]:
        kind, stamp, size, cpu = row.split()
        stamp, cpu = int(stamp)-origin, int(cpu)
        if cpu < 0 or samples and (stamp < samples[-1][0] or cpu < samples[-1][1]):
            raise ValueError('Invalid dispatch clock')
        samples.append((stamp, cpu, kind))
        if kind == 'C':
            if start is not None:
                raise ValueError('Nested control callback')
            start = stamp
        elif kind == 'F':
            if start is None:
                raise ValueError('Unpaired control callback')
            controls.append((start, stamp))
            start = None
        elif kind in ('K', 'Y', 'L', 'T') and start is None:
            raise ValueError('Control event outside callback')
        elif kind == 'R' and start is not None:
            raise ValueError('Missing control return')
    states = []
    for row in lines:
        if not row.startswith('S '):
            continue
        _, begin, state, end = row.split()
        begin, end, state = int(begin)-origin, int(end)-origin, int(state)
        if end < begin or (states and begin < states[-1][1]) or state not in range(1,6):
            raise ValueError('Invalid thread sample')
        states.append((begin, end, state))
    return samples, controls, states


def dispatch_window(trace, start, end):
    samples, controls, states = trace
    if start >= end:
        return None
    overlap = [min(end,b)-max(start,a) for a,b in controls if a < end and b > start]
    points = [p for p in samples if start <= p[0] <= end]
    result = dict(controlUs=sum(overlap), controlCount=len(overlap), observations=len(points))
    if states:
        # 采样本身可能跨越停顿。仅统计完整落在窗口内的查询，不按点数推算驻留时间。
        inside = [(a,b,k) for a,b,k in states if start <= a and b <= end]
        edges = [start, *(a for a,_,_ in inside), end]
        result['thread'] = dict(samples=len(inside), waiting=sum(k==3 for _,_,k in inside),
            running=sum(k==1 for _,_,k in inside),
            maxQueryUs=max((b-a for a,b,_ in inside), default=0),
            maxIntervalUs=max(b-a for a,b in zip(edges,edges[1:])))
    # 两侧最近的样本给出覆盖窗口的 CPU 增量，包含两端额外时间。
    left = next((p for p in reversed(samples) if p[0] <= start), None)
    right = next((p for p in samples if p[0] >= end), None)
    if left and right:
        result['cover'] = dict(startUs=left[0], endUs=right[0], cpuUs=right[1]-left[1],
                               before=left[2], after=right[2])
    # 另列完全落在观察窗口内的间隔。
    if len(points) >= 2:
        a,b = max(zip(points, points[1:]), key=lambda ab:ab[1][0]-ab[0][0])
        result.update(sampledUs=points[-1][0]-points[0][0], cpuUs=points[-1][1]-points[0][1],
                      longest=dict(startUs=a[0], endUs=b[0], before=a[2], after=b[2],
                                   wallUs=b[0]-a[0], cpuUs=b[1]-a[1]))
    return result


def queue_reserve(queued, consumed, empty, start, end):
    """对照同一服务端输出线程的累计帧位置。窗口包含起点，不含终点。"""
    if end <= start:
        raise ValueError('Invalid reserve window')
    def before(rows, stamp):
        return next((n for n,t in reversed(rows) if t < stamp), 0)
    pushed, popped = before(queued,start), before(consumed,start)
    last, read = before(queued,end), before(consumed,end)
    if not 0 <= popped <= pushed <= last or not popped <= read <= last:
        raise ValueError('Invalid reserve cursors')
    return dict(startUs=start, endUs=end, queuedBefore=pushed, consumedBefore=popped,
                initialFrames=pushed-popped, addedFrames=last-pushed,
                consumedFrames=read-popped, remainingFrames=last-read,
                underruns=[n for n,t in empty.items() if start <= t < end])


def server_timing(lines, events, windows, origin, spread):
    # R 是每次收到的字节数，Q 和 D 是输出线程的累计写、读位置。
    trace = None
    frontiers = [row for row in lines if row.startswith('Z ')]
    if lines and len(lines[0].split()) == 4:
        trace = dispatch_trace(lines, origin)
        lines = [row for row in lines if not row.startswith(('S ', 'Z '))]
        lines = [row.rsplit(' ',1)[0] for row in lines if not row.startswith(('C ', 'F ', 'K ', 'Y '))]
    sockets = socket_times(lines, origin) if any(row.startswith('H ') for row in lines) else []
    if any(row.startswith(('P ', 'V ')) for row in lines):
        readable_times(lines, sockets, origin)
    if frontiers:
        if not trace or len(frontiers) != len(trace[2]) or not sockets:
            raise ValueError('Incomplete socket sampling')
        sampled_readiness(frontiers, lines, sockets, origin)
    received, queued, consumed, empty = [], [], [], {}
    total = read = written = 0
    clocks = {}
    monitor, queries = [], []
    query = None
    for line in lines:
        kind, stamp, size = line.split()
        stamp, size = int(stamp)-origin, int(size)
        if kind in ('H', 'A', 'X', 'B', 'E', 'P', 'I', 'V'):
            continue
        thread = kind in ('R', 'M', 'L', 'T')
        if stamp < clocks.get(thread, stamp) or size < 0 or size % 4:
            raise ValueError('Invalid server time or frame')
        clocks[thread] = stamp
        frames = size//4
        if kind == 'M' and frames:
            monitor.append(stamp)
        elif kind == 'L' and query is None:
            query = stamp
        elif kind == 'T' and query is not None:
            queries.append((query, stamp))
            query = None
        elif kind == 'R' and frames:
            total += frames
            received.append((total, stamp))
        elif kind == 'Q' and written < frames <= total:
            written = frames
            queued.append((written, stamp))
        elif kind == 'D' and read < frames <= written:
            read = frames
            consumed.append((read, stamp))
        elif kind == 'U' and frames == read:
            empty[frames] = stamp
        else:
            raise ValueError('Unexpected server cursor')
    if query is not None or not total or total != written or total != read or total != events[-1][3]:
        raise ValueError('Incomplete server trace')
    if [r[0] for r in received] != [q[0] for q in queued]:
        raise ValueError('Mismatched server blocks')
    stages = []
    i = j = 0
    for event in events:
        if event[0] != 'W':
            continue
        start, end, release = event[1], event[3], event[19]
        if end <= (stages[-1]['end'] if stages else 0) or end > total:
            raise ValueError('Unexpected client cursor')
        while received[i][0] < end:
            i += 1
        while consumed[j][0] < end:
            j += 1
        arrived, enqueued, dropped = received[i][1], queued[i][1], consumed[j][1]
        if arrived < start-spread or not arrived <= enqueued <= dropped:
            raise ValueError('Inconsistent client/server times')
        stages.append(dict(end=end, releaseUs=release, receivedUs=arrived,
                           queuedUs=enqueued, consumedUs=dropped,
                           releaseToReceiveUs=arrived-release, receiveToQueueUs=enqueued-arrived))
        if sockets:
            stages[-1]['socket'] = dict(sockets[i], releaseToHeaderUs=sockets[i]['headerUs']-release)
    if not stages or stages[-1]['end'] != total:
        raise ValueError('Incomplete client writes')
    def activity(stage):
        start, end = stage['releaseUs'], stage['receivedUs']
        overlaps = [min(end, b)-max(start, a) for a,b in queries
                    if a < end and b > start and start < end]
        return dict(monitorCallbacks=sum(start < t < end for t in monitor),
                    queryOverlapUs=sum(overlaps), overlappingQueries=len(overlaps))

    slow = max(stages, key=lambda s:s['releaseToReceiveUs'])
    slow.update(activity(slow))
    for window in windows:
        frame = window['frame']
        window['server'] = dict(next(s for s in stages if s['end'] > frame),
                                underrunUs=empty.get(frame))
        window['server'].update(activity(window['server']))
    summary = {}
    if sockets:
        summary = dict(socketBlocks=len(sockets), fullAtHeader=sum(s['availableBytes'] >= s['bytes'] for s in sockets),
                       maxReadUs=max(s['readUs'] for s in sockets),
                       maxWaitUs=max(s['waitUs'] for s in sockets),
                       injected=sum(s['injected'] for s in sockets))
        ready = [s for s in stages if 'readyBeforeHeaderUs' in s['socket']]
        if ready:
            summary.update(readyWrites=len(ready),
                           longestReady=max(ready, key=lambda s:s['socket']['readyBeforeHeaderUs']))
        if frontiers:
            sampled = [s for s in stages if 'sampledReadyUs' in s['socket']]
            summary.update(socketSamples=len(frontiers), sampledReadyWrites=len(sampled))
            if sampled:
                summary['longestSampled'] = max(sampled, key=lambda s:s['socket']['sampledReadyUs'])
        bounded = [s for s in stages if 'incompleteUs' in s['socket']]
        if bounded:
            summary['latestIncomplete'] = max(bounded, key=lambda s:s['socket']['incompleteUs']-s['releaseUs'])
    if trace:
        # 客户端释放时钟有对齐误差。只有服务端交付比释放明确更晚时才比较。
        for stage in [slow, *(w['server'] for w in windows)]:
            if stage['queuedUs'] > stage['releaseUs'] + spread:
                stage['reserve'] = queue_reserve(queued, consumed, empty,
                                                 stage['releaseUs'], stage['queuedUs'])
        summary['controlCount'] = len(trace[1])
        summary['drains'] = sum(p[2] == 'K' for p in trace[0])
        summary['queriesBeforeLastBlock'] = sum(p[2] == 'L' for p in trace[0])
        summary['delayedDrainUs'] = [p[0] for p in trace[0] if p[2] == 'Y']
        if summary['delayedDrainUs']:
            delay, = summary['delayedDrainUs']
            finish, = (b for a,b in trace[1] if a <= delay < b)
            summary['drainReserve'] = queue_reserve(queued, consumed, empty, delay, finish)
            # 只把停顿返回后新收到的音频计作恢复，不误认已在两线程间传递的旧包。
            resumed = next((q for (_,r),(_,q) in zip(received,queued) if r >= finish), None)
            if resumed is not None:
                summary['untilRefill'] = queue_reserve(queued, consumed, empty, delay, resumed)
        if trace[1]:
            a,b = max(trace[1], key=lambda pair: pair[1]-pair[0])
            summary['longestControl'] = dict(startUs=a, endUs=b,
                events=''.join(k for t,_,k in trace[0] if a <= t <= b),
                dispatch=dispatch_window(trace, a, b))
        summary['maxControlUs'] = max((b-a for a,b in trace[1]), default=0)
        for stage in [slow, summary.get('longestReady'), summary.get('longestSampled'),
                      *(w['server'] for w in windows)]:
            if not stage:
                continue
            header = stage['socket']['headerUs']
            stage['dispatch'] = dispatch_window(trace, stage['releaseUs'], header)
            if 'sampledReadyUs' in stage['socket']:
                sampled_at = header-stage['socket']['sampledReadyUs']
                stage['afterSample'] = dispatch_window(trace, sampled_at, header)
                if stage.get('underrunUs') is not None:
                    stage['sampleBeforeEmptyUs'] = stage['underrunUs']-sampled_at
            if 'readyBeforeHeaderUs' in stage['socket']:
                ready_at = header-stage['socket']['readyBeforeHeaderUs']
                stage['afterReady'] = dispatch_window(trace, ready_at, header)
    return dict(**summary, blocks=len(received), frames=total, pops=len(consumed),
                emptyFrames=sorted(empty), slowReceive=slow, monitorCallbacks=len(monitor),
                queries=len(queries), maxQueryUs=max((b-a for a,b in queries), default=0),
                slowQueue=max(stages, key=lambda s:s['receiveToQueueUs']))


def codec_timing(events, result, server=None):
    # 原生记录的墙钟与单调时钟在同一回调末尾采样。只报告可核对的对齐结果。
    origins = [row[17] - row[2] for row in events]
    if max(origins) - min(origins) > 1000:
        raise ValueError('Unstable trace clock')
    origin = max(origins)
    blocks = result.pop('blocks')
    for row in blocks:
        row[2] -= origin
        row[3] -= origin
    if any(row[3] < row[2] for row in blocks) or any(
            sum(b[1] for b in blocks if b[0] == i) != n
            for i, n in enumerate(result['frames'], 1)):
        raise ValueError('Incomplete decoder trace')
    markers = [t-origin for t in result.pop('markerUs', [])]
    if markers or 'markStartUs' in result:
        last_write = next(e[1] for e in reversed(events) if e[0]=='W')
        ends = [t-origin for t in result.pop('endUs')]
        starts = [t-origin for t in result.pop('markStartUs')]
        result.update(ending_times(blocks, starts, markers, ends, last_write,
                                   max(origins)-min(origins)))
        needs = [(n, t-origin, b) for n,t,b in result.pop('needs')]
        result.update(drain_timing(needs, result['frames'], starts[-1], markers[-1], ends[0]))
    from pulse_client_play import locate_gaps, gap_evidence, write_intervals, refresh_report, release_report
    windows = locate_gaps([row[:17] for row in events], result['gaps'] or [], [])
    if server is not None:
        if any(len(row) != 20 for row in events):
            raise ValueError('Server trace requires release and source probes')
        result['server'] = server_timing(server.read_text().splitlines(), events, windows,
                                         origin, max(origins)-min(origins))
    if len(events[0]) == 20 or os.environ.get('SA_RELEASE_TRACE') == '1':
        result['release'] = release_report(events, windows, 19)
    for window in windows:
        window['evidence'] = gap_evidence(window)
        window['intervals'] = write_intervals(window)
        first = next(row[1] for row in window['events']
                     if row[0]=='W' and row[3]>=window['frame'])
        last = window['bounds']['startUs']
        window['blocks'] = [b for b in blocks if b[2]<=last+1000 and b[3]>=first-1000]
    if len(events[0]) == 19:
        if result['sourceRate'] != 48000 or result['rate'] != 44100:
            raise ValueError('Unexpected resampling ratio')
        samples = source_budget(events, blocks, result['decodedUs']*48000//1000000,
                                max(origins)-min(origins))
        if markers:
            submissions = result.pop('firstSubmitUs', None)
            if submissions is not None:
                submissions = [t-origin for t in submissions]
            result['handoffs'] = handoffs(events, result['frames'], markers,
                max(origins)-min(origins), blocks, submissions, result['decodedUs']*48000//1000000)
        result.update(peakScheduled=max(s[3] for s in samples),
                      maxConfirmedHeld=max(s[4] for s in samples),
                      heldAtCollect=sum(e[0]=='C' and s[4]>0 for e,s in zip(events,samples)),
                      collects=sum(e[0]=='C' for e in events))
        for window in windows:
            times = {e[1] for e in window['events']}
            window['sourceBudget'] = [s for s in samples if s[0] in times]
    replies = sum(row[12] >= 0 for row in events)
    if os.environ.get('SA_SERVICE_TRACE') == 'active' and not replies:
        raise ValueError('Missing service replies')
    if os.environ.get('SA_SERVICE_TRACE') == 'refresh':
        result['refresh'] = refresh_report(events, windows)
    result.update(replies=replies)
    result.update(clockSpreadUs=max(origins)-min(origins), blockCount=len(blocks),
                  windows=windows, writes=sum(e[0]=='W' for e in events))


def flush_timing(events, samples):
    # 只接受最后一次回收后、末次写入前的完整转换。时钟调用有开销，保留原始差值。
    if len(samples) != 1 or len(samples[0]) != 9:
        raise ValueError('Missing or repeated flush sample')
    frames, *points = samples[0]
    wall, cpu = points[::2], points[1::2]
    if wall != sorted(wall) or cpu != sorted(cpu) or cpu[0] != 0:
        raise ValueError('Unordered flush clocks')
    last = max(i for i, e in enumerate(events) if e[0] == 'W')
    poll, write = events[last-1:last+1]
    if (last < 1 or poll[0] != 'C' or not poll[2] <= wall[0] <= wall[3] <= write[1]
            or frames <= 0 or write[3] - poll[3] != frames):
        raise ValueError('Flush does not match final write')
    report = dict(frames=frames, pollToWriteUs=write[1]-poll[2],
                  beforeSampleUs=wall[0]-poll[2], afterSampleUs=write[1]-wall[3])
    for i, key in enumerate(('beforeConvert', 'convert', 'afterConvert')):
        report[key] = dict(wallUs=wall[i+1]-wall[i], cpuUs=cpu[i+1]-cpu[i])
    return report


def slot_timing(trace, result, server=None):
    # 第二次打开的输出从零计数，不能用来证明第一段已播放。
    generations = trace.split('G\n')
    if generations[0] or len(generations) != result['opens'] + 1:
        raise ValueError('Missing output generation')
    rows = [line.split() for line in generations[1].splitlines()
            if line.startswith(('C ', 'W '))]
    origins = [int(row[17])-int(row[2]) for row in rows]
    if not origins or max(origins)-min(origins) > 1000:
        raise ValueError('Missing or unstable slot clock')
    need = result['needWallUs']
    offset = max(origins)-need
    target = (result['frames'][0]*147+159)//160
    polls = [row for row in rows if row[0]=='C']
    index = next((i for i,row in enumerate(polls) if int(row[4]) >= target), None)
    if index is None:
        raise ValueError('Missing first completion')
    confirmed = int(polls[index][2])+offset
    result.pop('needWallUs')
    times = result['fromNeedUs']
    result['slotTrace'] = dict(target=target, polls=index+1,
        clockSpreadUs=max(origins)-min(origins), confirmedUs=confirmed,
        previousUs=int(polls[index-1][2])+offset if index else None,
        previousFrames=int(polls[index-1][4]) if index else None,
        confirmedFrames=int(polls[index][4]),
        eventAfterConfirmUs=times['credit']-confirmed,
        requestAfterEventUs=times['slot']-times['credit'])
    if server is None:
        return
    reads = [(int(t)-need, int(size)//4) for kind,t,size,_ in
             map(str.split, server.read_text().splitlines()) if kind=='D']
    if not reads or any(t2<t or n2<n for (t,n),(t2,n2) in zip(reads,reads[1:])):
        raise ValueError('Invalid first output cursor')
    crossing = next((i for i,(_,n) in enumerate(reads) if n >= target), None)
    if crossing is None or reads[crossing][0] > confirmed+max(origins)-min(origins):
        raise ValueError('Server read does not support completion')
    # 原生轮询结束时间、已归还帧、缓存读位置、样本年龄和主动刷新回复。
    samples = [[int(r[2])+offset, int(r[4]), int(r[5]), int(r[11]),
                int(r[12])+offset if int(r[12]) >= 0 else None, int(r[14])]
               for r in polls[:index+1] if int(r[2])+offset >= 0]
    result['slotTrace'].update(serverReads=reads[:crossing+1],
        confirmAfterReadUs=confirmed-reads[crossing][0], samples=samples)


def trial(tmp,out,files,rate,index=None, mono=False, source_rate=48000, capacity_us=None, fixed=False):
    env = dict(os.environ,CLIENT_ROOT=str(tmp),CLIENT_FILES=files, CLIENT_RATE=str(source_rate), CLIENT_CHANNELS="1" if mono else "2")
    env['CLIENT_WAITING_OGG'] = '1' if '--waiting-ogg' in sys.argv else '0'
    slot = '--slot-trace' in sys.argv
    slot_server = tmp/'slot-server.trace' if '--slot-server' in sys.argv else None
    if slot:
        trace = tmp/'slot.trace'
        trace.unlink(missing_ok=True)
        env.update(SA_SLOT_TRACE='1', SA_TIMELINE=str(trace))
    env['CLIENT_FIXED_WATERMARK'] = '1' if fixed else '0'
    env['CLIENT_CAPACITY_US'] = '' if capacity_us is None else str(capacity_us)
    if index is not None:
        trace = tmp/f'tail-{index}.trace'
        env['SA_TIMELINE'] = str(trace)
    if '--codec-trace' in sys.argv:
        env['SA_CODEC_TRACE'] = '1'
    (tmp/'sequence.json').unlink(missing_ok=True)
    command = runner(env, out.parent)
    with recording(tmp,'production',sink='converted',rate=rate):
        proc = subprocess.run(command,cwd=ROOT/'example',env=env,text=True,
                              stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=45)
        if proc.returncode or 'All tests passed!' not in proc.stdout:
            details = tmp/'sequence.json'
            info = json.loads(details.read_text()) if details.exists() else {}
            if slot and info and trace.exists():
                slot_timing(trace.read_text(), info, slot_server)
            print(json.dumps(dict(files=files,capacityUs=capacity_us,error=proc.stdout[-1200:], **info)),flush=True)
            return False
    raw=(tmp/'production.s16le').read_bytes()
    data=(tmp/'expected.pcm').read_bytes()
    if all(name.endswith('.pcm') for name in files.split(',')):
        if data != b''.join((tmp/name).read_bytes() for name in files.split(',')):
            raise ValueError('PCM source changed')
    if mono:
        data = b''.join(data[i:i+2]*2 for i in range(0,len(data),2))
    if source_rate == 32000:
        length = ((len(data)//4*441+319)//320)*4
        expected = subprocess.run([out/'client','2048','flush','32000'],
                                  input=data+bytes(256*4),capture_output=True,check=True).stdout[:length]
        if len(expected) != length or not any(expected[-4:]):
            raise ValueError('Invalid 32 kHz reference')
    else:
        expected=reference(out,data) if rate==44100 else data
    if not raw or len(raw)%4 or not any(expected):
        raise ValueError('Missing reference or capture')
    first=lambda pcm: next((i for i in range(0,len(pcm),4) if any(pcm[i:i+4])),len(pcm))
    offset=first(raw)-first(expected)
    end=offset+len(expected)
    exact=offset>=0 and raw[offset:end]==expected and not any(raw[end:])
    result=dict(files=files,rate=rate,sourceRate=source_rate,source=len(data)//4,target=len(expected)//4,
                exact=exact,trailing=(len(raw)-end)//4)
    if ',' in files:
        result.update(json.loads((tmp/'sequence.json').read_text()))
    if slot:
        slot_timing(trace.read_text(), result, slot_server)
    if capacity_us is not None or '--codec-orders' in sys.argv or '--reserve' in sys.argv:
        if capacity_us is not None and result['decodedUs'] != capacity_us:
            raise ValueError('Decoded capacity mismatch')
        if fixed and (result['startupUs'], result['resumeUs']) != (15000,15000):
            raise ValueError('Watermark mismatch')
        gaps, trailing = queue_diagnostic(raw, offset, expected)
        result.update(capacityUs=capacity_us, channels=1 if mono else 2, gaps=gaps,
                      contentMatches=gaps is not None, trailing=trailing)
    passed=exact and result['trailing']>=rate//5
    if index is not None:
        events, flushes = [], []
        for line in trace.read_text().splitlines():
            kind, *values = line.split()
            if kind == 'F':
                flushes.append(list(map(int, values)))
            else:
                events.append([kind, *map(int, values)])
        writes = [i for i,row in enumerate(events) if row[0]=='W']
        if len(writes)<2 or events[-1][3:5] != [len(expected)//4]*2:
            raise ValueError('Incomplete production timeline')
        if flushes or '--flush-trace' in sys.argv:
            result['flush'] = flush_timing(events, flushes)
        if '--codec-trace' in sys.argv:
            server_trace = tmp/f'server-{index}.trace' if '--server-trace' in sys.argv else None
            codec_timing(events, result, server_trace)
            if env.get('SA_NEED_FIRST') == '1' and result['needAfterMarkUs'] > 0:
                raise ValueError('Drain notification did not precede mark acknowledgement')
            if '--reserve' in sys.argv and 'untilRefill' not in result['server']:
                raise ValueError('Missing injected drain or subsequent refill')
        last = writes[-1]
        split = events[writes[-2]][3]
        gaps = result['gaps'] if 'gaps' in result else queue_diagnostic(raw, offset, expected)[0]
        gap = tail_gap(gaps, split)
        result.update(index=index,tailFrames=len(expected)//4-split,
                      silentFrames=gap,
                      matchesWithoutGap=gaps == [] or (gap is not None and gap > 0 and len(gaps) == 1),
                      window=events[max(0,last-5):last+3])
    if not passed:
        result['artifacts']=save_failure(out,data,raw,expected,result).name
    print(json.dumps(result),flush=True)
    return passed


def main(out, shared=False):
    results=[]
    cases = ['1.pcm', '1.pcm,1.pcm', '1151.pcm,2305.pcm,20544.pcm',
             'a.mp3', 'a.aac', 'a.ogg', 'a.mp3,a.aac', 'a.ogg,a.mp3',
             'tail1.pcm', 'tail12.pcm', 'tail24.pcm']
    mono = '--mono' in sys.argv
    source_rate = 32000 if '--rate32' in sys.argv else 48000
    trace_codecs = '--codec-trace' in sys.argv
    if '--flush-trace' in sys.argv and not trace_codecs:
        raise ValueError('Flush timing requires --codec-trace')
    orders = '--codec-orders' in sys.argv
    cycles = '--cycles' in sys.argv
    rotate = '--rotate' in sys.argv
    if '--server-trace' in sys.argv and (not trace_codecs or shared):
        raise ValueError('Server trace needs a private server per codec trial')
    reserve = '--reserve' in sys.argv
    fixed = '--fixed-watermark' in sys.argv
    if fixed and not reserve:
        raise ValueError('Use --fixed-watermark with --reserve')
    if reserve and ('--server-trace' not in sys.argv or rotate or orders):
        raise ValueError('Use --reserve with server timing and original codec order')
    if rotate and not cycles:
        raise ValueError('Use --rotate with --cycles only')
    if cycles and (orders or not trace_codecs):
        raise ValueError('Use --cycles with --codec-trace only')
    codecs = '--codecs' in sys.argv or trace_codecs or orders
    if codecs and (mono or source_rate != 48000 or '--queue' in sys.argv):
        raise ValueError('Codec fixtures require 48 kHz stereo')
    waiting = '--waiting-ogg' in sys.argv
    if '--slot-trace' in sys.argv and (not waiting or not os.getenv('CLIENT_WAITING_CHUNK')):
        raise ValueError('Use --slot-trace with --waiting-ogg and CLIENT_WAITING_CHUNK')
    if '--slot-server' in sys.argv and '--slot-trace' not in sys.argv:
        raise ValueError('Use --slot-server with --slot-trace')
    if waiting and set(sys.argv[2:]) - {'--waiting-ogg', '--slot-trace', '--slot-server'}:
        raise ValueError('Run --waiting-ogg alone or with --slot-trace')
    queue = '--queue' in sys.argv or codecs or waiting
    converted_only = mono or source_rate == 32000 or queue
    with tempfile.TemporaryDirectory() as root:
        tmp = Path(root)
        if waiting:
            fixtures(tmp)
            cases = []
            head = int(os.getenv('CLIENT_HEAD_FRAMES', '240'))
            if head not in (239, 240, 241):
                raise ValueError('Expected 239, 240 or 241 source frames')
            first = random.Random(240).randbytes(240*4)
            for capacity in (15000, 20000, 40000):
                size = capacity*48//1000 - head
                rest = size+head-240
                pcm = first + random.Random(rest).randbytes(rest*4)
                (tmp/f'head-{size}.pcm').write_bytes(pcm[:head*4])
                (tmp/f'{size}.pcm').write_bytes(pcm[head*4:])
                cases.append((f'head-{size}.pcm,{size}.pcm,a.ogg', capacity))
        elif codecs:
            fixtures(tmp)
            names = ['a.mp3', 'a.aac', 'a.ogg'] * (3 if cycles else 1)
            cases = ([(','.join(order), capacity) for order in itertools.permutations(names)
                      for capacity in (120000, None)] if orders else
                     [(','.join(names), capacity) for capacity in (15000, 20000, 40000)])
            if reserve:
                capacities = (40000, 60000, 120000, 500000 if fixed else None)
                cases = [(','.join(names), capacity) for capacity in capacities]
            if rotate:
                # 维持相同的总时长和积压限制，只替换同一时刻播放的编码。
                cases = [(','.join(names[i:]+names[:i]), 15000) for i in (1, 2)]
        elif queue:
            names = ['queue-a.pcm', 'queue-b.pcm', 'queue-c.pcm']
            cases = [(','.join(names), capacity) for capacity in (15000, 20000, 40000)]
            for name, size in zip(names, (1151, 2305, 20544)):
                (tmp/name).write_bytes(random.Random(size).randbytes(size*(2 if mono else 4)))
        elif converted_only:
            prefix = 'mono' if mono else 'stereo'
            width = 2 if mono else 4
            tail = f'{prefix}-tail.pcm'
            cases = [tail, f'{prefix}-a.pcm,{prefix}-b.pcm,{tail}']
            (tmp/tail).write_bytes(bytes(159*width) + (16000).to_bytes(2,'little')*(width//2))
            for name, size in [('a',1151), ('b',2305)]:
                (tmp/f'{prefix}-{name}.pcm').write_bytes(random.Random(size).randbytes(size*width))
        else:
            fixtures(tmp)
        series = not converted_only and '--tail-series' in sys.argv
        if series:
            cases = ['a.mp3,a.aac'] * 6
        for rate in ([44100] if series or converted_only else [44100, 48000]):
            for index,group in enumerate([cases] if shared and not series else [[case] for case in cases]):
                if '--server-trace' in sys.argv:
                    os.environ['SA_PRIVATE_TIMES'] = str(tmp/f'server-{index}.trace')
                if '--slot-server' in sys.argv:
                    path = tmp/'slot-server.trace'
                    path.unlink(missing_ok=True)
                    os.environ.update(SA_PRIVATE_TIMES=str(path), SA_FIRST_OUTPUT_ONLY='1')
                with tempfile.TemporaryDirectory() as runtime, private_server(
                        tmp, runtime, no_rewinds=True, fixed_rates=rate==44100, disable_shm=queue) as server:
                    subprocess.run(['pactl','load-module','module-null-sink','sink_name=converted',
                                    'format=s16le',f'rate={rate}','channels=2','norewinds=true'],
                                   check=True,stdout=subprocess.DEVNULL)
                    subprocess.run(['pactl','set-default-sink','converted'],check=True)
                    os.environ['PULSE_SINK']='converted'
                    for item in group:
                        files, capacity = item if queue else (item, None)
                        try:
                            results.append(trial(tmp,out,files,rate,index if series or trace_codecs else None,mono=mono,source_rate=source_rate,capacity_us=capacity,fixed=fixed))
                        except (RuntimeError, TimeoutError) as error:
                            logs = {p.name: p.read_text(errors='replace')[-1200:]
                                    for p in tmp.glob('*.log')}
                            print(json.dumps(dict(files=files,rate=rate,error=str(error),
                                                  logs=logs)),flush=True)
                            results.append(False)
                            if server.poll() is not None:
                                raise RuntimeError(f'Private server exited: {server.returncode}') from error
    return int(not all(results))


if __name__=='__main__':
    sys.exit(main(Path(sys.argv[1]).resolve(), '--shared' in sys.argv))
