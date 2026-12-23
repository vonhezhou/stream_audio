"""Exercise the streaming client prototype against the private PulseAudio monitor."""
import json
import os
import random
from pathlib import Path
import subprocess
import sys
import tempfile

from linux_wave import private_server, recording, ROOT
from pulse_client_tail import convert


def check_pressure(captured, expected, mode, stops):
    # 仅允许显式暂停所在的一段静音，其他位置和内容均逐字节检查。
    passed = captured == expected
    if len(stops) != {'sequence': 0, 'pause': 1, 'stall': 3}[mode]:
        raise ValueError(f'Unexpected interruptions for {mode}: {stops}')
    if any(not any(expected[i:i+4]) for i in range(0,len(expected),4)):
        raise ValueError('Ambiguous silent reference')
    gaps = []
    for i in range(0, len(captured), 4):
        if any(captured[i:i+4]):
            continue
        if not gaps or sum(gaps[-1]) != i//4:
            gaps.append([i//4, 0])
        gaps[-1][1] += 1
    if mode == 'pause':
        low, high, _ = stops[0]
        passed = (len(gaps)==1 and low<=gaps[0][0]<=high and
                  gaps[0][1]>=4410//2 and
                  captured[:gaps[0][0]*4] + captured[sum(gaps[0])*4:]==expected)
    return passed, gaps


def release_report(events, windows, width):
    # 每次写入只对应一个客户端释放时刻。服务端时钟只用于对照，不能代替写出。
    if any(len(row) != width + 1 for row in events):
        raise ValueError('Missing release trace column')
    writes = []
    for row in events:
        released = row[-1]
        if row[0] == 'W':
            if not row[1] <= released <= events[-1][2]:
                raise ValueError('Missing or unordered write release')
            writes.append((row, released))
        elif released != -1:
            raise ValueError('Release without write')
    if not writes:
        raise ValueError('Empty release trace')
    for w in windows:
        row, released = next((r,t) for r,t in writes if r[3] > w['frame'])
        sample = row[13] if row[1] <= row[13] <= row[12] else None
        w['dispatch'] = dict(startUs=row[1], returnUs=row[2], releaseUs=released,
                             sampleUs=sample, replyUs=row[12])
    # 后面的回执、容量和段界分析仍使用原始列数。检查通过后才移除扩展列。
    for row in events:
        row.pop()
    delays = sorted(t-r[1] for r,t in writes)
    report = dict(count=len(writes), afterReturn=sum(t>r[2] for r,t in writes),
                  medianUs=delays[len(delays)//2], maxUs=delays[-1])
    # 采样可早于客户端释放。保留有序样本的最大间隔及对应帧，避免只分析失败轮。
    ordered = [(r[13]-t, r[3], t, r[13]) for r,t in writes if t <= r[13] <= r[12] <= events[-1][2]]
    if ordered:
        delay, frame, released, sampled = max(ordered)
        report['longestToSample'] = dict(count=len(ordered), targetEnd=frame,
                                         releaseUs=released, sampleUs=sampled, delayUs=delay)
    return report


def refresh_report(events, windows):
    # 用查询所在轮结束到下一次原生调用之间的空档分组。采样时间不是收包时间。
    samples = []
    for i, row in enumerate(events):
        if row[12] < 0:
            continue
        if row[0] != 'C' or row[12] < row[1]:
            raise ValueError('Invalid refresh response')
        if row[13] < row[1] or row[13] > row[12]:
            continue
        next_start = events[i+1][1] if i+1 < len(events) else None
        samples.append([row[1], row[2], next_start, row[13], row[12], row[3],
                        row[14], row[15], row[16]])
    if not samples:
        raise ValueError('Missing synchronized refresh samples')
    for w in windows:
        t = w['bounds']['startUs']
        before = [s for s in samples if s[0] < t]
        after = [s for s in samples if s[0] >= t]
        w['refresh'] = before[-2:] + after[:2]
    groups = {}
    for label, idle in [('idle', True), ('busy', False)]:
        rows = [s for s in samples if s[2] is not None and (s[2]-s[1] >= 1000) == idle]
        if rows:
            lag = sorted(s[3]-s[1] for s in rows)
            groups[label] = dict(count=len(rows), beforeNext=sum(s[3]<s[2] for s in rows),
                                 medianUs=lag[len(lag)//2], maxUs=max(lag))
    return groups


def service_bounds(events, frame):
    # 写位置会随客户端提交而更新。仅使用同连接响应及首次实际读过接缝的回执。
    following = next(i for i, row in enumerate(events)
                     if row[0] == 'W' and row[3] > frame)
    start = events[following][1]
    read = next((row for row in events[following:] if row[5] > frame), None)
    if read is None:
        raise ValueError('Missing read past boundary')
    reply = events[following][12]
    if 0 <= reply < start:
        raise ValueError('Reply predates submission')
    upper = min(reply, read[2]) if reply >= 0 else read[2]
    resume = next((row for row in events[following:]
                   if row[8] == 1 and row[5] > frame and row[10] >= 0 and
                   row[5] - row[10] == frame), None)
    return dict(startUs=start, upperUs=upper, firstRead=read, resume=resume)


def gap_evidence(window):
    """区分下一块写入前已耗尽、同连接回复确认和恢复位置吻合。"""
    frame, size = window['frame'], window['silence']
    events = window['events']
    bound = window['bounds']
    i = next(i for i, e in enumerate(events)
             if e[0] == 'W' and e[1] == bound['startUs'] and e[3] > frame)
    event = events[i]
    # playing 为 0 时 since_underrun 记录已耗尽的帧数。
    before = any(e[5] == frame and e[8] == 0 and e[10] > 0 for e in events[:i])
    sample = len(event) == 17 and event[1] <= event[13] <= event[12]
    exact = sample and event[16] == 0 and event[14] == frame and event[15] == size
    return dict(emptyBeforeWrite=before, exactAtReply=exact,
                resumedHere=bound['resume'] is not None,
                sampleDelayUs=event[13]-event[1] if sample else None)


def locate_gaps(events, gaps, stops):
    # 回采坐标包含所有已插入的静音，设备游标只计提交过的目标帧。
    windows = []
    skipped = 0
    writes = [i for i, row in enumerate(events) if row[0] == 'W']
    for offset, length in gaps:
        frame = offset - skipped
        skipped += length
        index = next((i for i in writes if events[i][3] >= frame), None)
        if index is None:
            raise ValueError('Gap beyond submitted audio')
        boundary = events[index][3] == frame
        following = next((i for i in writes if i > index), None)
        if boundary and following is None:
            raise ValueError('Missing write after internal gap')
        last = following if boundary else index
        window = events[max(0, index-2):last+5]
        bounds = service_bounds(events, frame) if len(events[index]) >= 13 else None
        windows.append(dict(frame=frame, silence=length, boundary=boundary, bounds=bounds,
                            afterStop=any(sent==frame for _,sent,_ in stops),
                            events=window))
    return windows


def write_intervals(window):
    """按提交边界分开计时。时钟快照早于返回时保留负偏移。"""
    if not window['boundary']:
        return None
    frame = window['frame']
    writes = [row for row in window['events'] if row[0]=='W']
    index = next(i for i, row in enumerate(writes) if row[3]==frame)
    prev, current = writes[index:index+2]
    if prev[2] > current[1] or current[1] > current[2]:
        raise ValueError('Non-monotonic writes')
    sample = gap_evidence(window)['sampleDelayUs']
    cost = current[2]-current[1]
    return dict(betweenUs=current[1]-prev[2], writeUs=cost,
                afterUs=None if sample is None else sample-cost)


def stage_report(events, marks, windows):
    if [mark[0] for mark in marks] != [0, 1, 2]:
        raise ValueError('Missing or duplicate stage')
    writes = [row for row in events if row[0]=='W']
    results = []
    for index, frame, start, end in marks:
        i = next(i for i, row in enumerate(writes) if row[3]==frame)
        prev, current = writes[i:i+2]
        low, high = (current[1:3] if index==1 else (prev[2], current[1]))
        if not low <= start < end <= high:
            raise ValueError('Interruption outside selected interval')
        gap = next((w['silence'] for w in windows if w['frame']==frame), 0)
        # 仅将恢复后首个时钟回收周期内的同批写入计入首次补写。
        first = events.index(current)
        batch = current[3]
        for event in events[first+1:]:
            if event[0] != 'W':
                break
            batch = event[3]
        secondary = [w['frame'] for w in windows if frame < w['frame'] <= batch] if gap else []
        results.append(dict(refill=batch-frame, secondary=secondary, stage=['before','queued','after'][index],frame=frame,
                            startUs=start,endUs=end,gap=gap,writes=[prev,current]))
    return results


def trial(out, tmp, capacity, mode, frames):
    data = bytes((17*i + 31) & 255 for i in range(frames*4))
    tiny_tail = '--tiny-tail' in sys.argv or '--configured-tail' in sys.argv
    if tiny_tail:
        data = random.Random(frames).randbytes((frames-1)*4) + b'\x80\x3e' * 2
    stages = '--stages' in sys.argv
    timeline = stages or '--timeline' in sys.argv
    pressure = timeline or '--pressure' in sys.argv
    env = os.environ.copy()
    env.pop('SA_STAGE_PROBE', None)
    if stages:
        env['SA_STAGE_PROBE'] = '1'
        env.setdefault('SA_SERVICE_TRACE', 'active')
    if timeline:
        log = tmp / f'{capacity}-{mode}.trace'
        env['SA_TIMELINE'] = str(log)
    if pressure:
        data = random.Random(frames).randbytes(frames*4)
    path = tmp/'input.raw'
    path.write_bytes(data)
    target = ((frames*147+159)//160)*4
    expected = convert(out/'client', data + bytes(256*4), 4096, 'flush')[:target]
    flags = sys.argv[2:]
    if timeline:
        flags = ['--pressure']
    elif '--tiny-tail' in flags:
        flags = ['--tiny']
    with recording(tmp, 'stream', sink='converted', rate=44100):
        proc = subprocess.run(['dart', 'packages/stream_audio_linux/tool/client_play.dart',
                               out/'client.dylib', path, str(capacity), mode, *flags],
                              cwd=ROOT, env=env, capture_output=True, text=True, timeout=20)
        if proc.returncode:
            raise RuntimeError(proc.stderr)
        result = json.loads(proc.stdout)
    raw = (tmp/'stream.s16le').read_bytes()
    if not raw or len(raw) % 4:
        raise ValueError('Invalid capture')
    start = next(i for i in range(0,len(raw),4) if any(raw[i:i+4]))
    end = next(i+4 for i in range(len(raw)-4,-1,-4) if any(raw[i:i+4]))
    captured = raw[start:end]
    first = next((i//4 for i,(a,b) in enumerate(zip(captured,expected)) if a!=b),None)
    result.update(capacity=capacity,mode=mode,target=target//4,captured=len(captured)//4,
                  firstDiff=first, exact=captured==expected,
                  trailing=(len(raw)-end)//4)
    content = b''.join(captured[i:i+4] for i in range(0,len(captured),4)
                       if any(captured[i:i+4]))
    result.update(nonSilent=len(content)//4,contentMatches=content==expected)
    passed = result['exact']
    if tiny_tail:
        _, result['gaps'] = check_pressure(captured, expected, 'sequence', [])
        result.update(lastFrame=captured[-4:].hex(), expectedLast=expected[-4:].hex())
    if pressure:
        passed, result['gaps'] = check_pressure(
            captured, expected, mode, result['interruptions'])
        result['continuous'] = passed
        if timeline:
            if not result['contentMatches']:
                raise ValueError('Cannot align corrupted audio')
            events, marks = [], []
            for line in log.read_text().splitlines():
                kind, *values = line.split()
                if kind=='I':
                    marks.append(list(map(int, values)))
                else:
                    events.append([kind, *map(int, values)])
            if not events or events[-1][3:5] != [target//4]*2:
                raise ValueError('Incomplete native timeline')
            result['windows'] = locate_gaps(events, result['gaps'], stops=result['interruptions'])
            if len(events[0]) == 18 or env.get('SA_RELEASE_TRACE') == '1':
                result['release'] = release_report(events, result['windows'], 17)
            for window in result['windows']:
                window['evidence'] = gap_evidence(window)
                window['intervals'] = write_intervals(window)
            if stages:
                result['stages'] = stage_report(events, marks, result['windows'])
            result['service'] = env.get('SA_SERVICE_TRACE','passive')
            result['underflows'] = sorted({row[6] for row in events if row[6]>=0})
            result['replies'] = sum(row[12]>=0 for row in events)
            if result['service']=='refresh':
                result['refresh'] = refresh_report(events, result['windows'])
            if result['service']=='active' and not result['replies']:
                raise ValueError('No timing replies')
            result['writes'] = sum(row[0]=='W' for row in events)
            result['resumePositions'] = sorted({row[5]-row[10] for row in events
                if row[8]==1 and row[5]>row[10]>=0})
            result['nativeUs'] = sum(row[2]-row[1] for row in events if row[0] in ('W','C'))
            result['calls'] = len(events)
            samples = sorted(row[13]-row[1] for row in events if row[0]=='W' and
                             row[1]<=row[13]<=row[12])
            result['timedReplies'] = len(samples)
            if samples:
                result['sampleUs'] = [samples[len(samples)//2],samples[len(samples)*99//100],samples[-1]]
            result['pendingWrites'] = sum(row[0]=='W' and row[7]>0 for row in events)
            result.pop('trace')
    print(json.dumps(result), flush=True)
    return passed and result['trailing']>=8820 and result['converted']


def main(out, sustained):
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp),tmp,no_rewinds=True,fixed_rates=True,
            disable_shm=bool({'--tiny','--tiny-tail','--configured-tail','--cadence','--pressure','--timeline','--stages'}.intersection(sys.argv))) as server:
        subprocess.run(['pactl','load-module','module-null-sink','sink_name=converted',
                        'format=s16le','rate=44100','channels=2','norewinds=true'],
                       check=True,stdout=subprocess.DEVNULL)
        subprocess.run(['pactl','set-default-sink','converted'],check=True)
        os.environ['PULSE_SINK']='converted'
        cases = ([(1920, 96001), (5760, 96001), (24000, 96001)] if sustained else
                 [(1920, 3456), (5760, 3456), (1920, 24000), (5760, 24000), (1920, 1), (36, 48)])
        if '--tiny' in sys.argv:
            cases = [(19, 18), (19, 48), (24, 48), (32, 48), (36, 48), (37, 48)]
        if '--tiny-tail' in sys.argv:
            cases = [(36, 160), (37, 160), (1920, 160)]
        if '--configured-tail' in sys.argv:
            cases = [(37, 160), (159, 160), (160, 160)]
        if '--cadence' in sys.argv:
            cases = [(ms*48, 9601) for ms in [5, 10, 15, 20, 30, 40]]
        modes = ['direct','sequence']
        if '--pressure' in sys.argv or '--timeline' in sys.argv:
            cases = [(ms*48, 96001) for ms in [15,20,40]]
            modes = ['sequence', 'pause', 'stall']
        if '--stages' in sys.argv:
            cases = [(ms*48, 96001) for ms in [15,20,40,120]]
            modes = ['sequence']
        results = []
        for cap,n in cases:
            for mode in modes:
                try:
                    results.append(trial(out,Path(tmp),cap,mode,n))
                except (RuntimeError, TimeoutError) as error:
                    logs = {p.name: p.read_text(errors='replace')[-1200:]
                            for p in Path(tmp).glob('*.log')}
                    print(json.dumps(dict(capacity=cap,mode=mode,error=str(error),
                                          server=server.poll(),logs=logs)),flush=True)
                    results.append(False)
                    if server.returncode is not None:
                        raise
        return int(not all(results))


if __name__ == '__main__':
    if sys.argv[2:] not in ([], ['--sustained'], ['--tiny'], ['--tiny-tail'], ['--configured-tail'], ['--cadence'], ['--pressure'], ['--timeline'], ['--stages']):
        raise ValueError('Expected output directory and optional --sustained, --tiny, --tiny-tail, --configured-tail, --cadence, --pressure --timeline or --stages')
    sys.exit(main(Path(sys.argv[1]).resolve(), bool(sys.argv[2:])))
