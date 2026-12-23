"""Match archived macOS output initialization with the app's own XPC and VoiceIO logs."""
from collections import defaultdict
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess

from sequence_timing import correlate, read_trace

ROOT = Path(__file__).parent / 'results'


def trials():
    for name in ('output-immediate', 'output-preparation', 'output-reverse',
                 'launch-offset', 'fine-node', 'tap-compare', 'long-node'):
        yield ROOT / '2026-12-21' / name
    yield ROOT / '2026-12-22/process-activity'


def inputs():
    system = {}
    for path in [*ROOT.glob('2026-12-21/*/system.json'),
                 *ROOT.glob('2026-12-22/process-activity/*/system.json')]:
        for row in json.loads(path.read_text()):
            if row.get('voiceIO'):
                if row['pid'] in system:
                    raise ValueError('Ambiguous report')
                system[row['pid']] = row
    for trial in trials():
        for path in sorted(trial.rglob('playback.jsonl*')):
            directory = path.parent
            events, lines = read_trace(directory)
            pid = events[0]['pid']
            playing, = [int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')]
            node = correlate(events, lines).get('node')
            loss = None if not node else bool(node.get('missingPrefixFrames') or node.get('replacements'))
            yield pid, playing, system.get(pid), loss, (directory/'pause.json').exists()


def connection_event(pending, row, pid, msg, stamp):
    # 同一进程可能复用连接地址。限于本次激活至首次失效，地址不写入归档。
    token, sep, action = msg.partition('] ')
    if not sep or not token.startswith('[0x'):
        return
    key = (pid, token)
    if action.startswith('activating connection:'):
        pending.discard(key)
        if 'name=com.apple.cmio.registerassistant' in action:
            if 'activationUs' in row:
                raise ValueError(f'Duplicate activation for {pid}')
            row['activationUs'] = stamp
            pending.add(key)
    elif key in pending:
        if action.startswith('failed to do a bootstrap look-up:'):
            if 'lookupFailedUs' in row:
                raise ValueError(f'Duplicate failure for {pid}')
            row['lookupFailedUs'] = stamp
        elif action.startswith('invalidated'):
            pending.remove(key)
            if action.startswith('invalidated after a failed init'):
                row['invalidatedUs'] = stamp


def collect():
    # 只保留样例进程的初始化时间和报告栈中可直接读出的调用标识。
    records = sorted(inputs(), key=lambda r: r[1])
    windows = []
    for pid, playing, report, _, _ in records:
        begin = playing - 13000000
        end = max(playing + 14000000, report['recordUs'] if report else 0) + 1000000
        if windows and begin <= windows[-1][1] + 30000000:
            windows[-1][1] = max(end, windows[-1][1])
        else:
            windows.append([begin, end])
    by_pid = {pid: (playing, report) for pid, playing, report, _, _ in records}
    if len(by_pid) != len(records):
        raise ValueError('Repeated PID')
    rows = defaultdict(dict)
    pending = set()
    predicate = ('(process == "stream_audio_example" AND (eventMessage CONTAINS '
                 '"AVAUVoiceIOInitializeListenersForBundleID" OR eventMessage CONTAINS '
                 '"cmio.registerassistant" OR subsystem == "com.apple.xpc")) OR (process == "sandboxd" AND '
                 'eventMessage CONTAINS "Sandbox: stream_audio_example(" AND '
                 'eventMessage CONTAINS "cmio.registerassistant")')
    for start, stop in windows:
        def local(us):
            return datetime.fromtimestamp(us / 1000000).strftime('%Y-%m-%d %H:%M:%S')
        data = subprocess.check_output(['/usr/bin/log', 'show', '--style', 'ndjson', '--info',
                                        '--start', local(start), '--end', local(stop),
                                        '--predicate', predicate], text=True)
        for line in data.splitlines():
            event = json.loads(line)
            msg = event.get('eventMessage', '')
            match = re.match(r'Sandbox: stream_audio_example\((\d+)\) deny.*cmio\.registerassistant', msg)
            pid = int(match[1]) if match else event.get('processID')
            if pid not in by_pid:
                continue
            stamp = round(datetime.strptime(event['timestamp'], '%Y-%m-%d %H:%M:%S.%f%z').timestamp() * 1000000)
            playing, report = by_pid[pid]
            if match:
                if not report or abs(stamp - report['recordUs']) > 1000:
                    continue
                key = 'stackUs'
                # 系统可能分多行写出调用栈，不能将缺失的后半段关联给另一个 PID。
                if 'DefaultOutputObserver.start' in msg:
                    rows[pid]['observer'] = True
                if 'HALSystem::InitializeShell' in msg:
                    rows[pid]['hal'] = True
            elif abs(stamp - playing) > 13000000:
                continue
            elif event.get('subsystem') == 'com.apple.xpc':
                connection_event(pending, rows[pid], pid, msg, stamp)
                continue
            elif 'AVAUVoiceIOInitializeListenersForBundleID:' in msg:
                key = 'voiceUs'
            else:
                continue
            if key in rows[pid]:
                raise ValueError(f'Duplicate {key} for {pid}')
            rows[pid][key] = stamp
    return [dict(pid=pid, **rows[pid]) for pid in sorted(by_pid)]


def summarize(records):
    indexed = {row['pid']: row for row in records}
    source = list(inputs())
    if len(indexed) != len(records) or set(indexed) != {s[0] for s in source}:
        raise ValueError('Missing or duplicate playback PID')
    groups = defaultdict(list)
    for pid, playing, report, loss, forced in source:
        row = indexed[pid]
        begin, failed, end, voice = (row[key] for key in
                                    ('activationUs', 'lookupFailedUs', 'invalidatedUs', 'voiceUs'))
        if not begin <= failed <= end <= voice < playing or playing - begin > 13000000:
            raise ValueError(f'Unexpected initialization timing for {pid}')
        if report and (not row.get('hal') or abs(row['stackUs'] - report['recordUs']) > 1000):
            raise ValueError(f'Unmatched HAL stack for {pid}')
        if forced:
            label = 'injected'
        elif not report:
            label = 'noReport'
        elif report['reportUs'] < playing:
            label = 'beforePlaying'
        else:
            label = 'duringPlayback'
        groups[label].append((end-begin, playing-end,
                              report['reportUs']-end if report else None, loss))
    result = {}
    for label, values in groups.items():
        duration, lead, delay, loss = zip(*values)
        result[label] = dict(count=len(values), lookupUs=[min(duration), max(duration)],
                             leadUs=[min(lead), max(lead)], missing=loss.count(True),
                             intactTags=loss.count(False), untagged=loss.count(None))
        if label == 'duringPlayback':
            result[label]['reportMinusInvalidationUs'] = sorted(delay)
    return result


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--collect', action='store_true', help='Read matching macOS unified logs')
    args = parser.parse_args()
    if args.collect:
        rows = collect()
        summarize(rows)
        print(json.dumps(rows, indent=2))
    else:
        rows = json.loads((ROOT/'2026-12-22/audio-init.json').read_text())
        print(json.dumps(summarize(rows), indent=2))
