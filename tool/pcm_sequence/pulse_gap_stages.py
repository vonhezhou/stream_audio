"""将已回采的间隙与同一帧的服务端耗尽事件对齐。"""
import json
from pathlib import Path
import sys

from pulse_production import tail_gap


def classify(row, window):
    frame = window['frame']
    server = window['server']
    empty = server['underrunUs']
    spread = row['clockSpreadUs']
    if not window['boundary'] or empty is None or frame not in row['server']['emptyFrames']:
        raise ValueError('Missing matching underrun at write boundary')
    start = window['bounds']['startUs']
    writes = [e for e in window['events'] if e[0] == 'W' and e[1] == start and e[3] > frame]
    if len(writes) != 1 or writes[0][3] != server['end'] or spread < 0:
        raise ValueError('Inconsistent refill write')
    release, receive, queued = (server[k] for k in ('releaseUs', 'receivedUs', 'queuedUs'))
    if not start <= release <= writes[0][2] or receive > queued or queued < empty:
        raise ValueError('Unordered refill')
    tail = frame == row['target'] - row['tailFrames']
    stamps = {}
    if tail:
        end = start - row['writeAfterEndUs']
        ready = end - row['endAfterReadyUs']
        if ready > end or end > start + spread or server['end'] != row['target']:
            raise ValueError('Inconsistent EOF timing')
        stamps.update(ready=ready, eof=end)
    stamps.update(write=start, release=release, receive=receive, queue=queued)
    # 释放回调可晚于服务接收。事件未能明确排序时保留不确定性。
    if any(abs(t-empty) <= spread for t in stamps.values()):
        stage = 'uncertain'
    elif empty > receive:
        stage = 'receiveToQueue'
    elif empty > release:
        stage = 'releaseToReceive'
    elif empty > start:
        stage = 'writeToRelease'
    elif not tail:
        stage = 'beforeWrite'
    elif empty > end:
        stage = 'eofToWrite'
    elif empty > ready:
        stage = 'readyToEof'
    else:
        stage = 'beforeReady'
    return dict(frame=frame, silence=window['silence'], tail=tail, stage=stage,
                spreadUs=spread, relativeToEmptyUs={k: v-empty for k,v in stamps.items()})


def final_poll(row):
    # 最后一轮回收含路由检查。只在落于 EOF 和末次写入之间时计入。
    writes = [e for e in row['window'] if e[0] == 'W' and e[3] == row['target']]
    if len(writes) != 1:
        raise ValueError('Missing final write')
    start = writes[0][1]
    eof = start - row['writeAfterEndUs']
    polls = [e for e in row['window'] if e[0] == 'C' and eof <= e[1] < start]
    if len(polls) != 1 or polls[0][1] - eof <= row['clockSpreadUs']:
        return None
    _, begin, end = polls[0][:3]
    if not begin <= end <= start:
        raise ValueError('Overlapping final poll and write')
    return dict(eofToPollUs=begin-eof, pollUs=end-begin, pollToWriteUs=start-end)


def analyze(row):
    gaps = row['gaps']
    if gaps is None or len(gaps) != len(row['windows']):
        raise ValueError('Missing gap evidence')
    skipped = 0
    for (offset, size), window in zip(gaps, row['windows']):
        if (offset-skipped, size) != (window['frame'], window['silence']):
            raise ValueError('Capture and server coordinates disagree')
        skipped += size
    return dict(capacityUs=row['capacityUs'], exact=row['exact'], finalPoll=final_poll(row),
                tailSilence=tail_gap(gaps, row['target']-row['tailFrames']),
                gaps=[classify(row, w) for w in row['windows']])


if __name__ == '__main__':
    for name in sys.argv[1:]:
        path = Path(name)
        for index, line in enumerate(path.read_text().splitlines(), 1):
            print(json.dumps(dict(file=path.parent.name+'/'+path.name, line=index,
                                  **analyze(json.loads(line)))))
