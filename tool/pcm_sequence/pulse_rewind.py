"""Cross-check a PulseAudio 17 null sink trace against the original freeze report."""
import argparse
import json
from pathlib import Path
import re
import sys


def rewind_frames(log, *, three=False):
    # 仅匹配独占空输出的起播、暂停、续播，忽略销毁旧流触发的回卷。
    frames = []
    pending = None
    mono = None
    for line in log.splitlines():
        if '[null-sink]' not in line:
            continue
        if 'due to end of underrun' in line or 'due to corking' in line:
            pause = 'due to corking' in line
            if pending is not None or pause != (len(frames) % 3 == 1):
                raise ValueError('Unexpected rewind order')
            pending = pause
        elif pending is not None:
            request = re.search(r'Have to rewind (\d+) bytes on implementor', line)
            if request:
                if not pending or mono is not None:
                    raise ValueError('Unexpected input rewind')
                mono = int(request[1])
            actual = re.search(r'module-null-sink.c: Rewound (\d+) bytes', line)
            if actual:
                size = int(actual[1])
                # 48 kHz s16，输入单声道，输出双声道。要求两侧回卷帧数一致。
                if size % 4 or (pending and mono != size // 2):
                    raise ValueError('Unaligned or unmatched rewind')
                frames.append(size // 4)
                pending = mono = None
    if pending is not None or not frames or len(frames) % (9 if three else 6):
        raise ValueError('Incomplete rewind pairs')
    return frames


def prefilled_frames(log):
    # 原生探针每次开流先 cork 再写入。每对操作依次有两个初始开流和一次撤销重开。
    groups = []
    for line in log.splitlines():
        if '[null-sink]' not in line:
            continue
        if 'due to corking' in line:
            groups.append([])
            continue
        mono = re.search(r'Have to rewind (\d+) bytes on implementor', line)
        actual = re.search(r'module-null-sink.c: Rewound (\d+) bytes', line)
        if 'due to end of underrun' in line:
            event = 'request'
        elif mono:
            event = ('mono', int(mono[1]))
        elif actual:
            size = int(actual[1])
            if size % 4:
                raise ValueError('Unaligned stereo rewind')
            event = size//4
        else:
            continue
        if not groups:
            raise ValueError('Unexpected rewind before prefill')
        groups[-1].append(event)
    if not groups or len(groups) % 5:
        raise ValueError('Incomplete prefill pairs')

    def start(events):
        # 合并到同一回执的请求只计一次。另有独立回执时才累加。
        total = 0
        while events:
            if events[0] != 'request':
                raise ValueError('Missing prefill request')
            while events and events[0] == 'request':
                events = events[1:]
            if not events or not isinstance(events[0], int):
                raise ValueError('Missing prefill rewind')
            total += events[0]
            events = events[1:]
        return total

    def pause(events):
        if (len(events) < 2 or not isinstance(events[1], int)
                or events[0] != ('mono', events[1]*2)):
            raise ValueError('Mismatched input rewind')
        return events[1]

    result = []
    for i in range(0, len(groups), 5):
        first, held, second, stopped, replay = groups[i:i+5]
        # 每次销毁流还会有一个独立回卷回执，不能计入播放起点。
        if (not first or not second or len(held) < 5 or len(stopped) != 3
                or len(replay) < 3 or not all(isinstance(g[-1], int)
                                              for g in (held, stopped, replay))):
            raise ValueError('Incomplete prefill or close')
        result.extend([start(first), pause(held), start(held[2:-1]),
                       start(second), pause(stopped), start(replay[:-1])])
    return result


def compare(rows, log, *, prefilled=False):
    frames = prefilled_frames(log) if prefilled else rewind_frames(log)
    count = len(frames) // 3
    if len(rows) != count * 2:
        raise ValueError('Wave and trace counts differ')
    for index, row in enumerate(rows):
        channel, i = divmod(index, count)
        start, pause, resume = frames[3*i:3*i+3]
        cursor = row['frozen']
        if (row['channel'] != channel or row['round'] != i // 2 or
                (cursor is not None) != bool(i % 2)):
            raise ValueError('Unexpected wave order')
        yield dict(channel=channel, segment=i, startFrames=start, pauseFrames=pause,
                   resumeFrames=resume, startResidual=row['start']-1-start,
                   gapResidual=row['gapFrames']-(resume-pause),
                   cursorResidual=None if cursor is None else cursor-(row['before']-pause))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--prefilled', action='store_true')
    args = parser.parse_args()
    out = args.out
    if (out / 'three.txt').is_file():
        if args.prefilled:
            parser.error('Three-stream captures do not use native prefill')
        import numpy as np
        from pulse_freeze import analyze_three
        frames = rewind_frames((out / 'server.log').read_text(), three=True)
        raw = np.fromfile(out / 'freeze.s16le', '<i2').reshape(-1, 2)
        report = analyze_three(raw, (out / 'flutter.log').read_text(),
                               int((out / 'rounds.txt').read_text()), rewinds=frames)
        (out / 'rewind.json').write_text(json.dumps(report, indent=2) + '\n')
        sys.exit(int(any(not r['rewindMatches'] or not r['devicePassed'] for r in report)))
    report = list(compare(json.loads((out / 'freeze.json').read_text()),
                          (out / 'server.log').read_text(), prefilled=args.prefilled))
    (out / 'rewind.json').write_text(json.dumps(report, indent=2) + '\n')
    # 只评价日志对位移的解释，绝不改变原始波形验收结果。
    sys.exit(int(any(r['startResidual'] or r['gapResidual'] or r['cursorResidual']
                     for r in report)))
