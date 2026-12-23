"""Measure macOS diagnostic process scheduling alongside an independent observer."""
import argparse
from bisect import bisect_left, bisect_right
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from sequence_timing import block_handoff, correlate, correlate_blocks, dart_replies, main_cpu, read_trace


CAPTURE_LIMIT = 8 * 1024 * 1024


def capture(stream):
    # 超过预算时自动落盘保留原始证据，调用方拒绝将它当作内存对照。
    data = tempfile.SpooledTemporaryFile(max_size=CAPTURE_LIMIT)
    with stream:
        shutil.copyfileobj(stream, data, length=65536)
    return data


def launch_piped(command, env, path, readers, captures):
    child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    captures[path/'playback.jsonl'] = readers.submit(capture, child.stdout)
    captures[path/'stderr.log'] = readers.submit(capture, child.stderr)
    return child


def save_captures(root, captures, name):
    sizes = {}
    for file, task in captures.items():
        with task.result() as data, file.open('wb') as out:
            sizes[str(file.relative_to(root))] = data.tell()
            data.seek(0)
            shutil.copyfileobj(data, out)
    (root/name).write_text(json.dumps(sizes)+'\n')
    if max(sizes.values()) > CAPTURE_LIMIT:
        raise ValueError('Pipe capture exceeded RAM budget and spilled to disk')


def observe(children, period, threshold, duration=None):
    previous = time.time_ns() // 1000
    host = []
    deadline = None if duration is None else time.monotonic() + duration
    while any(child.poll() is None for child in children):
        if deadline is not None and time.monotonic() >= deadline:
            break
        time.sleep(period)
        now = time.time_ns() // 1000
        if now - previous >= threshold:
            host.append([previous, now])
        previous = now
    return host


def run(root, readers=None):
    app = Path(__file__).resolve().parents[2] / 'example/build/macos/Build/Products/Release/stream_audio_example.app/Contents/MacOS/stream_audio_example'
    root.mkdir(parents=True, exist_ok=False)
    children, captures = {}, {}
    for ms in (0, 200, 650):
        directory = root / str(ms)
        directory.mkdir()
        env = dict(os.environ, SEQUENCE_MODE='decoded', SEQUENCE_STALL_MS=str(ms))
        env.pop('SEQUENCE_TRIGGER', None)
        if readers:
            children[directory] = launch_piped([app], env, directory, readers, captures)
        else:
            with (directory/'playback.jsonl').open('w') as out, (directory/'stderr.log').open('w') as err:
                children[directory] = subprocess.Popen([app], stdout=out, stderr=err, env=env)
    host = observe(children.values(), .020, 100000)
    (root/'observer.json').write_text(json.dumps(host) + '\n')
    for directory, child in children.items():
        (directory/'exit-code').write_text(f'{child.wait()}\n')
    if captures:
        save_captures(root, captures, 'capture.json')
    return summarize(root)


def summarize(root):
    host = json.loads((root/'observer.json').read_text())
    failed = False
    for mode in (0, 200, 650):
        directory = root/str(mode)
        code = int((directory/'exit-code').read_text())
        try:
            events, lines = read_trace(directory)
            if any(e['phase'] == 'interrupted' for e in events):
                report = interruption(events, lines)
            else:
                report = correlate(events, lines)
            report['scheduler'] = scheduler(report['details'], lines, host)
        except (ValueError, KeyError, IndexError, OSError) as error:
            print(mode, 'cannot analyze', error, file=sys.stderr)
            failed = True
            continue
        (directory/'timing.json').write_text(json.dumps(report, indent=2)+'\n')
        print(mode, 'exit', code, 'gaps', report['gaps'], flush=True)
        failed |= bool(code or report['gaps'] or report['playbackFailed'])
    return int(failed)


def output_generations(events, lines, stop):
    # 仅用于固定长度、没有撤销或跳段的混合压测。重开后相同位置可再次出现。
    segment = events[0]['segmentUs']
    resets = [e['completed'] for e in events if e['phase'] == 'clockReset']
    if len(resets) + 1 != stop['opens']:
        return None
    completed = [(i, int(l.split()[2])) for i, l in enumerate(lines)
                 if l.startswith('PCM_SEND completed ')]
    starts = [i for i, l in enumerate(lines) if l.startswith('PCM_TIMING buffering 0 ')]
    if len(starts) != stop['opens'] or len(completed) != len(resets):
        return None
    previous = 0
    for start, end, count, (index, position) in zip(starts, starts[1:], resets, completed):
        if not start < index < end or count <= previous or position != (count - previous)*segment:
            return None
        previous = count
    return starts, resets


def collect_boundary(events, lines, stop):
    verified = output_generations(events, lines, stop)
    if not verified:
        return None
    starts, resets = verified
    previous = resets[-1] if resets else 0
    segment = events[0]['segmentUs']
    target = (stop['completed'] + 1 - previous)*segment
    if not 0 <= stop['positionUs'] < target:
        return None
    generation = lines[starts[-1]:]
    for i, line in enumerate(generation):
        if not line.startswith('PCM_TIMING '):
            continue
        _, state, pos, observed, main, *_ = line.split()
        if int(pos) != target:
            continue
        prefix = f'PCM_SEND {state} {pos} '
        sent = next((l for l in generation[i+1:] if l.startswith('PCM_SEND ')), None)
        if not sent or not sent.startswith(prefix):
            return None
        begin, end = map(int, sent.split()[3:])
        at = stop['epochUs']
        if not 0 < int(observed) <= int(main) <= begin <= end:
            return None
        return dict(segment=stop['completed']+1, output=stop['opens'], positionUs=target,
                    nativeMinusInterruptUs=int(observed)-at, mainMinusInterruptUs=int(main)-at,
                    sendMinusInterruptUs=begin-at)
    return None


def interrupted_handoff(events, lines, stop):
    # 每次重开归零输出字节，文件序号保持连续。截在第一条未标记的窗口读取之前，
    # 避免用尾段的回执填补前面缺失的记录。
    verified = output_generations(events, lines, stop)
    count = stop['marks']
    start = events[0]
    inputs = [e for e in events if e['phase'] == 'input']
    if (not verified or start['mode'] != 'decoded' or start['segmentUs'] != 384000
            or not 0 <= stop['completed'] <= count <= len(inputs) <= start['batches']):
        raise ValueError('Unverified interrupted playback prefix')
    starts, resets = verified
    if resets and resets[-1] > stop['completed']:
        raise ValueError('Invalid reset beyond completed prefix')
    boundaries = dict(zip(starts, [0]+resets))
    size = acknowledged = 0
    prefix = []
    for index, line in enumerate(lines):
        if index in boundaries and acknowledged != boundaries[index]*36864:
            raise ValueError('Output reset does not match block boundary')
        if line.startswith('PCM_ACK '):
            acknowledged += int(line.split()[2])
        if line.startswith('PCM_BLOCK '):
            if size >= count * 36864:
                break
            size += int(line.split()[3])
        if line.startswith(('PCM_BLOCK ', 'PCM_ACK ', 'PCM_NEXT ')):
            prefix.append(line)
    blocks = correlate_blocks(prefix, count, [], inputs=inputs[:count])
    intervals = blocks['longReadIntervals']
    return dict(marked=count, longReadIntervals=intervals,
                **block_handoff(prefix, intervals, resets=set(resets),
                                dart=dart_replies(events, marked=count)))


def interruption(events, lines):
    # 中断时可能仍有未送达的事件。仅报告 Dart 已观察到的欠载，不推断原生耗尽时刻。
    if (events[0]['phase'] != 'start' or events[-1]['phase'] != 'failed'
            or any(e['phase'] in ('drained', 'finished') for e in events)):
        raise ValueError('Inconsistent interruption')
    stop, = [e for e in events if e['phase'] == 'interrupted']
    cause, = [e for e in events if e['phase'] == 'playbackError']
    gaps = [e for e in events if e['phase'] == 'gap']
    if len(gaps) != stop['gaps'] or any(e['epochUs'] > stop['epochUs'] for e in gaps):
        raise ValueError('Inconsistent observed gap count')
    report = dict(playbackFailed=True, interrupted=stop, error=cause['error'],
                  clockResets=[e for e in events if e['phase'] == 'clockReset'],
                  gaps=len(gaps), details=[], observedGaps=gaps)
    if events[0].get('handoffTiming'):
        try:
            report['markedHandoff'] = interrupted_handoff(events, lines, stop)
        except ValueError as error:
            # 不完整的计时记录不能覆盖原始播放失败和已观察到的待处理边界。
            report['handoffError'] = str(error)
    if 'busyStall' in events[0]:
        report['mainCpu'] = main_cpu(lines, paging=events[0].get('taskPaging', False))
    if (events[0].get('mode') == 'decoded' and events[0].get('deliveryTiming')
            and 'main.collect ' in cause.get('stack', '') and cause['error'].startswith('TimeoutException')):
        report['collectBoundary'] = collect_boundary(events, lines, stop)
    return report


def scheduler(details, lines, host, threshold=100000):
    intervals = {'observer': host, 'pcm': [], 'main': []}
    for line in lines:
        if line.startswith('PCM_DELAY '):
            _, source, start, end = line.split()
            if source not in ('pcm', 'main') or int(end) - int(start) < threshold:
                raise ValueError('Invalid scheduling interval')
            intervals[source].append([int(start), int(end)])
    for detail in details:
        at = detail['epochUs']
        detail['overlapUs'] = {
            source: [[a-at, b-at] for a, b in spans if a <= at < b]
            for source, spans in intervals.items()
        }
    result = {key: len(value) for key, value in intervals.items()}
    # 同一主线程上的解码块回调与窗口读取，可排除整段定时器间隔都未执行任务的解释。
    activity = sorted(int(value) for line in lines if line.startswith('PCM_BLOCK ')
                      for value in line.split()[-2:])
    if activity:
        observed = []
        for begin, end in intervals['main']:
            left = bisect_right(activity, begin)
            right = bisect_left(activity, end)
            if left < right:
                observed.append(dict(beginUs=begin, endUs=end, samples=right-left,
                                     firstUs=activity[left], lastUs=activity[right-1]))
        result['mainWithBlockActivity'] = observed
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--pipes', action='store_true', help='Drain each stream before saving logs')
    parser.add_argument('--summarize', action='store_true', help='Rebuild reports from existing logs')
    args = parser.parse_args()
    if args.summarize:
        if args.pipes:
            parser.error('--pipes applies only to live runs')
        sys.exit(summarize(args.directory))
    with ThreadPoolExecutor(max_workers=6) as readers:
        sys.exit(run(args.directory, readers if args.pipes else None))
