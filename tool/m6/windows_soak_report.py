"""Check one 9600-batch Release AAC run and summarize comparable playback windows."""
import json
import sys
from pathlib import Path
from statistics import median


def require(condition, message):
    if not condition:
        raise ValueError(message)


def summarize(events, samples):
    require(len(events) >= 4 and events[0]['phase'] == 'start' and
            [e['phase'] for e in events[-3:]] == ['drained', 'disposed', 'finished'],
            'Incomplete run')
    require(len({row['pid'] for row in events + samples}) == 1, 'PID changed')
    end = events[-3]
    require(events[0]['batches'] == end['writes'] == 9600 and
            end['positionUs'] == 3686400000 and end['bufferedUs'] == 0 and
            end['outcome'] == 'completed', 'Unexpected playback result')
    playing = events[1:-3]
    if playing and playing[-1]['phase'] == 'eof':
        playing = playing[:-1]
    require(all(e['phase'] == 'playing' for e in playing), 'Playback failed')
    require(all(0 <= e['maxBufferedUs'] <= 500000 for e in playing + [end]),
            'Buffer exceeded budget')
    for a, b in zip(playing, playing[1:] + [end]):
        require(a['positionUs'] < b['positionUs'] and a['writes'] <= b['writes'],
                'Playback stalled or moved backwards')
    # 资源采样从启动进程时开始，应用时钟从 Dart 入口开始，避免混用两个计时原点。
    for rows, field, unit in [(samples, 'elapsedMs', 1000), (events, 'elapsedUs', 1000000)]:
        require(rows and rows[0][field] < 30 * unit, 'Missing initial sample')
        require(all(0 < b[field] - a[field] < 60 * unit for a, b in zip(rows, rows[1:])),
                'Missing at least one sampling interval')
    require(samples[-1]['elapsedMs'] > events[-2]['elapsedUs'] / 1000,
            'Missing final resource sample')
    steady = [s for s in samples if 300000 <= s['elapsedMs'] < 3600000]
    require(len(steady) >= 100, 'Insufficient steady playback samples')
    first, last = steady[0], steady[-1]
    cpu = (last['cpuMs'] - first['cpuMs']) / (last['elapsedMs'] - first['elapsedMs']) * 100
    result = {'pid': end['pid'], 'samples': len(samples), 'steadySamples': len(steady),
              'wallSeconds': end['wallUs'] / 1e6, 'gaps': end['gaps'],
              'maxBufferedUs': end['maxBufferedUs'], 'cpuPercentOfOneCore': round(cpu, 3)}
    # 用同样长度的窗口比较，而不是用进程尚在加载时的首个样本判定增长。
    platform = events[0].get('platform', 'windows')
    if platform == 'windows':
        metrics = [('workingSetBytes', 2**20), ('privateBytes', 2**20), ('threads', 1), ('handles', 1)]
    else:
        require(platform in ('macos', 'android', 'ios', 'linux') and events[0]['bytesPerBatch'] == 99,
                'Unexpected platform or silent fixture')
        metrics = [('rssBytes', 2**20)]
        if platform in ('android', 'linux'):
            metrics.append(('pssBytes', 2**20))
        if platform == 'linux':
            metrics.extend([('threads', 1), ('fds', 1)])
    require(all(a['cpuMs'] <= b['cpuMs'] for a, b in zip(samples, samples[1:])),
            'Process CPU clock moved backwards')
    for key, scale in metrics:
        require(all(s[key] > 0 for s in steady), f'Invalid {key} measurement')
        values = [s[key] / scale for s in steady]
        mid = len(values) // 2
        early = median(values[:10])
        late = median(values[-10:])
        result[key.replace('Bytes', 'MiB')] = {
            'min': round(min(values), 3), 'max': round(max(values), 3),
            'earlyMedian': round(early, 3), 'midMedian': round(median(values[mid-5:mid+5]), 3),
            'lateMedian': round(late, 3), 'delta': round(late - early, 3),
            'lastSample': round(samples[-1][key] / scale, 3)}
    return result


if __name__ == '__main__':
    directory = Path(sys.argv[1])

    def read(name):
        return [json.loads(line) for line in (directory / name).read_text().splitlines()]

    print(json.dumps(summarize(read('playback.jsonl'), read('resources.jsonl')), indent=2))
