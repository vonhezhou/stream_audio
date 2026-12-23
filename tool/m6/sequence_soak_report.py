"""Verify complete macOS, Android and native Apple sequence logs. Report memory trends without a synthetic pass limit."""
import json
import sys
from pathlib import Path
from statistics import mean, median


def require(condition, message):
    if not condition:
        raise ValueError(message)


def trend(steady, field):
    values_mib = [s[field] / 2**20 for s in steady]
    hours = [s['elapsedMs'] / 3600000 for s in steady]
    x, y = mean(hours), mean(values_mib)
    slope = sum((a-x)*(b-y) for a, b in zip(hours, values_mib)) / sum((a-x)**2 for a in hours)
    medians = []
    for minute in range(5, 60, 5):
        values = [s[field] / 2**20 for s in steady
                  if minute * 60000 <= s['elapsedMs'] < (minute + 5) * 60000]
        medians.append(round(median(values), 3))
    return {
        'steadyMin': round(min(values_mib), 3), 'steadyMax': round(max(values_mib), 3),
        'fiveMinuteMediansFromMinute5': medians,
        'lastMinusFirstMedian': round(medians[-1] - medians[0], 3),
        'linearSlopePerHour': round(slope, 3),
    }


def summarize(events, samples):
    require(events and events[0]['phase'] == 'start', 'Missing start')
    failed = events[-1]['phase'] == 'failed'
    stalls = [r for r in events if r['phase'] == 'stall']
    if any(r['phase'] == 'wake' for r in events):
        from sequence_timing import observed_stalls
        observed_stalls(events)
    ordinary = [r for r in events if r['phase'] not in ('stall', 'wake')]
    progress = [r for r in ordinary if r['phase'] not in ('gap', 'clockReset', 'failed')]
    released = [r['phase'] for r in progress[-2:]] == ['disposed', 'finished']
    if released:
        disposed, finished = progress[-2:]
        require(finished['elapsedUs'] - disposed['elapsedUs'] >= 35000000,
                'Missing 35 seconds after disposal')
        progress = progress[:-2]
    require(released or failed, 'Missing final observation')
    require(progress and progress[-1]['phase'] == 'drained' and
            all(e['phase'] == 'playing' for e in progress[1:-1]), 'Missing drain')
    require(len({r['pid'] for r in events + samples}) == 1, 'PID changed')
    start, end = progress[0], progress[-1]
    mode = start.get('mode', 'decoded')
    decoded = mode in ('decoded', 'mp3', 'adts', 'oggOpus')
    require(decoded or mode in ('pcm', 'single'), 'Unknown mode')
    batches = start.get('batches', start['requests'])
    require(batches == 9600 and start['requests'] == (1 if mode == 'single' else batches)
            and start['segmentUs'] == 384000,
            'Expected 9600 batches of 384 ms')
    require(end['decoders'] == (batches if decoded else 0)
            and end['completed'] == end['marks'] == start['requests']
            and end['wallUs'] >= 3600000000,
            'Incomplete playback or insufficient elapsed time')
    timeline = progress + ([disposed, finished] if released else [])
    for rows, field, unit in [(samples, 'elapsedMs', 1000), (timeline, 'elapsedUs', 1000000)]:
        require(rows and rows[0][field] < 30 * unit, 'Missing initial sample')
        require(all(0 < b[field] - a[field] < 60 * unit for a, b in zip(rows, rows[1:])),
                'Non-monotone time or missing sampling interval')
    require(samples[-1]['elapsedMs'] * 1000 > (disposed['elapsedUs'] if released else
                                               end['elapsedUs'] - 60000000), 'Missing final RSS')
    stall_ms = start.get('stallMs', 0)
    require(stall_ms in (0, 200, 650) and len(stalls) == (60 if stall_ms else 0)
            and end.get('stalls', 0) == len(stalls)
            and all(row['stalls'] == i + 1 and row['bufferedUs'] >= 450000 and
                    3 + 160*i <= row['completed'] < 3 + 160*(i+1)
                    for i, row in enumerate(stalls)), 'Incomplete stall injection')
    continuous = (end['positionUs'] == 3686400000 and not failed and ordinary == timeline)
    previous = 0
    for e in progress[1:]:
        continuous &= (e['positionUs'] > previous and e['opens'] == 1 and not e['backwards']
                       and e['gaps'] == 0 and 0 <= e['maxBufferedUs'] <= 500000)
        require(e['completed'] <= e['marks'] <= e['completed'] + 2 and
                (e['marks'] <= e['decoders'] <= e['completed'] + 2
                 if decoded else e['decoders'] == 0),
                'Decoder or marker backlog')
        previous = e['positionUs']

    # 排除加载和释放，按外部采样器自己的时间轴比较等长窗口。
    steady = [s for s in samples if 300000 <= s['elapsedMs'] < 3600000]
    require(len(steady) >= 100 and all(s['rssBytes'] > 0 for s in steady),
            'Insufficient steady playback samples')
    result = {
        'mode': mode, 'batches': batches,
        'playbackPassed': continuous, 'disposalObserved': released,
        'pid': start['pid'], 'samples': len(samples), 'steadySamples': len(steady),
        'completed': end['completed'], 'decoders': end['decoders'],
        'opens': end['opens'], 'marks': end['marks'],
        'wallSeconds': round(end['wallUs'] / 1e6, 3), 'mediaSeconds': batches * start['segmentUs'] / 1e6,
        'lastDevicePositionUs': end['positionUs'], 'backwards': end['backwards'],
        'gaps': end['gaps'], 'maxBufferedUs': end['maxBufferedUs'],
        'rssMiB': {
            **trend(steady, 'rssBytes'),
            'atDrain': round(end['rssBytes'] / 2**20, 3),
            'after35s': round(finished['rssBytes'] / 2**20, 3) if released else None,
        },
    }
    if 'platform' in start:
        gaps = [r for r in events if r['phase'] == 'gap']
        require(len(gaps) == end['gaps'] and
                all(r['gaps'] == i + 1 for i, r in enumerate(gaps)),
                'Missing or unordered buffering events')
        result['platform'] = start['platform']
        # 仅比较时间邻近性。Dart 在 sleep 期间无法收取原生的缓冲事件。
        if stall_ms:
            near = [sum(0 <= g['wallUs'] - s['wallUs'] - stall_ms * 1000 <= 100000
                        for g in gaps) for s in stalls]
            result.update(stallMs=stall_ms, stalls=len(stalls),
                          stallsWithGapWithin100ms=sum(n > 0 for n in near),
                          gapsOutsideStallWindows=len(gaps) - sum(near))
    if start.get('platform') == 'android':
        require(all((row.get('pssBytes') or 0) > 0 for row in samples),
                'Missing Android PSS sample')
        result['pssMiB'] = trend(steady, 'pssBytes')
        if released:
            result['pssMiB']['lastAfterDispose'] = round(samples[-1]['pssBytes'] / 2**20, 3)
    if any('footprintBytes' in row for row in samples):
        require(all((row.get('footprintBytes') or 0) > 0 for row in steady),
                'Missing steady footprint sample')
        result['footprintMiB'] = trend(steady, 'footprintBytes')
        result['peakLoad1m'] = max(row['load1m'] for row in samples)
    return result


def summarize_native(lines, samples, *, macos=False):
    require(len(lines) == 2 and lines[0].startswith('pid ') and int(lines[0][4:]) > 0,
            'Missing native start or drain')
    fields = lines[1].split()
    require(fields[:4] == ['completed', '9600', '3686400000', 'gaps'] and len(fields) == 5,
            'Incomplete native playback')
    gaps = int(fields[4])
    require(gaps >= 0, 'Invalid gap count')
    require(samples and samples[0]['elapsedSec'] < 30 and samples[-1]['elapsedSec'] > 3626.4,
            'Missing first or last minute of native samples')
    require(all(0 < b['elapsedSec'] - a['elapsedSec'] < 60 for a, b in zip(samples, samples[1:])),
            'Non-monotone time or missing native sample interval')
    require(all(s['rssBytes'] > 0 and s['footprintBytes'] > 0 for s in samples),
            'Missing native memory measurement')
    steady = [dict(s, elapsedMs=s['elapsedSec'] * 1000) for s in samples if 300 <= s['elapsedSec'] < 3600]
    return dict(platform='macos-native' if macos else 'ios-simulator-native', playbackPassed=gaps == 0, gaps=gaps,
                samples=len(samples), lastSampleSec=samples[-1]['elapsedSec'],
                rssMiB=trend(steady, 'rssBytes'), footprintMiB=trend(steady, 'footprintBytes'))


if __name__ == '__main__':
    directory = Path(sys.argv[1])

    def read(name):
        return [json.loads(line) for line in (directory / name).read_text().splitlines()]

    native = {'--ios-native', '--macos-native'}.intersection(sys.argv)
    if native:
        require(len(native) == 1, 'Choose one native platform')
        report = summarize_native((directory / 'playback.log').read_text().splitlines(),
                                  read('resources.jsonl'), macos='--macos-native' in native)
    else:
        report = summarize(read('playback.jsonl'), read('resources.jsonl'))
    print(json.dumps(report, indent=2))
    if not report['playbackPassed']:
        sys.exit('Playback failed. Memory statistics are diagnostic only.')
