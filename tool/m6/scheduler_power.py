"""Compare logged App Nap state and CoreAudio summaries with shared timer delays."""
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import sys

from scheduler_overlap import compare
from sequence_timing import read_trace


def extract(lines, offset_minutes):
    # log show --style compact 使用宿主本地时间，只保留毫秒精度与必要字段。
    zone = timezone(timedelta(minutes=offset_minutes))
    nap = []
    overload = []
    for line in lines:
        if 'Set AppNap state:' in line and 'stream_audio_example' in line:
            match = re.search(r'stream_audio_example>\(\d+\):(\d+)\].* active:([YN]) .* timer:Tier(\d+)', line)
            if not match:
                raise ValueError('Unknown App Nap record')
            pid, active, tier = match.groups()
            row = dict(pid=int(pid), active=active == 'Y', tier=int(tier))
        elif 'Audio IO Overload thread:' in line and 'coreaudiod[' in line:
            row = None
        else:
            continue
        dt = datetime.strptime(line[:23], '%Y-%m-%d %H:%M:%S.%f').replace(tzinfo=zone)
        stamp = int(dt.timestamp())*1000000 + dt.microsecond
        if row is None:
            overload.append(stamp)
        else:
            nap.append(dict(row, epochUs=stamp))
    return dict(offsetMinutes=offset_minutes, nap=nap, overloadUs=overload)


def overlap_state(changes, start, end):
    # 只推算日志所示状态。边缘一毫秒内的转换无法与微秒级探针定序。
    previous = [e for e in changes if e['epochUs'] + 1000 <= start]
    if not previous or any(start < e['epochUs'] + 1000 and e['epochUs'] < end for e in changes):
        return None
    return previous[-1]['active']


def report(root, records):
    intervals = compare(root)
    if not intervals:
        raise ValueError('Missing shared intervals')
    modes = {}
    for mode in (0, 200, 650):
        events, _ = read_trace(root/str(mode))
        pid = events[0]['pid']
        changes = sorted((e for e in records['nap'] if e['pid'] == pid), key=lambda e: e['epochUs'])
        if not changes:
            raise ValueError('Missing App Nap observation')
        states = [overlap_state(changes, d['startUs'], d['endUs']) for d in intervals]
        modes[mode] = dict(pid=pid, active=states.count(True), inactive=states.count(False),
                           uncertain=states.count(None), longestActive=states[0])
    # 仅比较系统日志的记录时刻。同毫秒的多行可能属于不同线程，不能计作独立故障。
    stamps = records['overloadUs']
    if not stamps:
        raise ValueError('Missing CoreAudio summaries')
    longest = intervals[0]
    return dict(shared=len(intervals), modes=modes, overloadLines=len(stamps),
                sharedWithLog=sum(any(d['startUs'] <= t < d['endUs'] for t in stamps)
                                  for d in intervals),
                nearestToLongestUs=min(max(longest['startUs']-t, t-longest['endUs'], 0)
                                       for t in stamps))


if __name__ == '__main__':
    if sys.argv[1] == '--extract':
        result = extract(sys.stdin, int(sys.argv[2]))
    else:
        path = Path(sys.argv[1])
        result = report(path, json.loads((path/'power.json').read_text()))
    print(json.dumps(result, indent=2))
