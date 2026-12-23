"""Check PulseAudio paired soaks, native controls or a continuous one-hour capture."""
import csv
import json
from pathlib import Path
from statistics import median
import sys


def mib(value):
    return round(value / 2**20, 3)


def seconds(time):
    # ps 的 etime 满一小时后改为 HH:MM:SS，CPU 时间仍可能以分钟计。
    prefix, _, secs = time.rpartition(':')
    hours, _, minutes = prefix.rpartition(':')
    return int(hours or 0)*3600 + int(minutes)*60 + float(secs)


def flutter_events(log, pcm, count):
    events = []
    for line in log.splitlines():
        value = line.removeprefix('Shell: ').strip()
        if value.startswith('{'):
            event = json.loads(value)
            if 'completed' in event:
                events.append(event)
    if ('All tests passed!' not in log or len({e['pid'] for e in events}) != 1 or
            [e['completed'] for e in events] != list(range(30, count, 30)) + [count]):
        raise ValueError(f'Incomplete {count}-request run')
    last = 0
    for e in events:
        if (e.get('pcm', False) != pcm or e['outputs'] != 1 or
                not e['completed'] <= e['marks'] <= min(count, e['completed']+1) or
                e['decoders'] != (0 if pcm else e['marks']) or e['elapsedMs'] <= last):
            raise ValueError(f'Invalid boundary counters at {e["completed"]}')
        last = e['elapsedMs']
    return events


def linux_rss(log, pcm, count):
    events = flutter_events(log, pcm, count)
    if any(e['rssBytes'] <= 0 for e in events):
        raise ValueError('Missing Linux RSS')
    after = [e['rssBytes'] for e in events if e['elapsedMs'] >= 60000]
    last = events[-1]
    report = {k: last[k] for k in ('elapsedMs', 'completed', 'outputs', 'marks', 'decoders')}
    report.update(samples=len(events), peakSampleMiB=mib(max(e['rssBytes'] for e in events)),
                  finalMiB=mib(last['rssBytes']))
    if after:
        report.update(minAfter60MiB=mib(min(after)), maxAfter60MiB=mib(max(after)))
    return report


def flutter(directory, pcm, count=2400):
    stop = 3600 if count == 9600 else 900
    events = flutter_events((directory / 'flutter.log').read_text(), pcm, count)
    last = events[-1]['elapsedMs']
    rows = resource_samples(directory, last, minimum_end=stop)
    windows = memory_windows(rows, 300, stop, 300)
    return dict(elapsedMs=last, outputs=events[-1]['outputs'], decoders=events[-1]['decoders'],
                marks=events[-1]['marks'], samples=len(rows), windows=windows,
                cpuPercentOfCore=round(100*(rows[-1][1]-rows[0][1])/(rows[-1][0]-rows[0][0]), 2))


def resource_samples(directory, elapsed_ms, *, minimum_end=0, first_deadline=60):
    rows = []
    for line in (directory / 'usage.txt').read_text().splitlines():
        elapsed, cpu, rss, footprint = line.split()
        rows.append((seconds(elapsed), seconds(cpu), int(rss)*1024, int(footprint)))
    if (not rows or rows[0][0] > first_deadline or rows[-1][0] < max(minimum_end, elapsed_ms/1000 - 15) or
            any(r[2] <= 0 or r[3] <= 0 for r in rows) or
            any(not 0 < b[0]-a[0] <= 15 or b[1] < a[1] for a, b in zip(rows, rows[1:]))):
        raise ValueError('Incomplete resource sampling')
    return rows


def memory_windows(rows, start_seconds, stop, interval):
    windows = []
    for start in range(start_seconds, stop, interval):
        samples = [r for r in rows if start <= r[0] < start+interval]
        windows.append(dict(startSeconds=start, samples=len(samples),
                            medianRssMiB=mib(median(r[2] for r in samples)),
                            medianFootprintMiB=mib(median(r[3] for r in samples)),
                            minFootprintMiB=mib(min(r[3] for r in samples)),
                            maxFootprintMiB=mib(max(r[3] for r in samples))))
    return windows


def native(path, interval):
    with path.open() as file:
        rows = [{k: int(v) for k, v in r.items()} for r in csv.DictReader(file)]
    if [r['playedSeconds'] for r in rows] != list(range(10, 481, 10)):
        raise ValueError('Incomplete native sampling')
    for r in rows:
        queued = r['writes'] * 1920 - r['returnedBytes']
        if (r['pollMs'] != interval or not 0 <= queued <= 48000 or
                r['returnedBytes'] < r['playedSeconds']*96000 or r['returnedBytes'] % 2 or
                not 0 <= r['pendingPolls'] <= r['polls']):
            raise ValueError('Inconsistent PCM accounting')
    end = rows[-1]
    if end['writes'] != 24000 or end['returnedBytes'] != 46080000:
        raise ValueError('Missing final drain')
    used = [r['footprintBytes'] for r in rows if r['playedSeconds'] >= 60]
    return dict(elapsedMs=end['elapsedMs'], returnedBytes=end['returnedBytes'],
                polls=end['polls'], pendingPolls=end['pendingPolls'],
                minAfter60MiB=mib(min(used)), maxAfter60MiB=mib(max(used)))


if __name__ == '__main__':
    root = Path(sys.argv[1])
    if (root / 'signal-report.json').is_file():
        signal = json.loads((root / 'signal-report.json').read_text())
        report = flutter(root, False, 9600)
        report['signal'] = signal
        print(json.dumps(report, indent=2))
        ok = (signal['passed'] and signal['frames'] == 9600*18432 and
              signal['covered'] >= signal['frames'] and signal['different'] == [0, 0]
              and max(signal['maxError']) <= 1 and signal['first'] is None)
        sys.exit(0 if ok else 1)
    report = {mode: flutter(root/mode, mode == 'pcm') for mode in ('mixed', 'pcm')}
    for interval in (5, 20):
        report[f'native{interval}'] = native(root/f'cycle{interval}.csv', interval)
    print(json.dumps(report, indent=2))
