"""Project the first empty content position after each periodic playback snapshot."""
import json
from pathlib import Path
import sys

from converter_clock import bounds, gap_phases, load_events
from converter_drift import MODES, TOL
from sequence_timing import correlate


def project(rows):
    # wallUs 和 lastEventAgeUs 由同一计时器采样。使用两次 wallUs 之差，
    # 不把进程启动耗时或转换日志的原点误差引入单进程估算。
    anchor = None
    gaps = []
    controls = []
    last_wall = last_position = -1
    for row in rows:
        phase = row['phase']
        if phase not in ('playing', 'gap'):
            continue
        wall, position, age = row['wallUs'], row['positionUs'], row['lastEventAgeUs']
        if (wall <= last_wall or position < last_position or row['backwards']
                or not 0 <= age <= wall or row['gaps'] != len(gaps) + int(phase == 'gap')):
            raise ValueError('Invalid playback clock or missing gap')
        last_wall, last_position = wall, position
        offset = wall - age - position
        if phase == 'playing':
            # 不用缓冲中、暂停中或上一轮欠载前的时钟充当正常播放锚点。
            if row['state'] != 'playing' or row['bufferedUs'] <= 0:
                anchor = None
                continue
            if anchor is not None:
                controls.append(offset - anchor[1])
            anchor = (row['elapsedUs'], offset)
        else:
            if row['state'] != 'buffering' or row['bufferedUs'] != 0:
                raise ValueError('Expected empty playback buffer')
            item = dict(reportUs=row['elapsedUs'], positionUs=position)
            if anchor is not None:
                # 相对于报告写出时刻，因此只扣前一条快照的年龄。负值也保留。
                delay = wall - position - anchor[1]
                item.update(anchorUs=anchor[0], estimatedDelayUs=delay)
                if delay >= 0:
                    item['projectedUs'] = row['elapsedUs'] - delay
            gaps.append(item)
            anchor = None
    return gaps, controls


def run(folder, events, mode, reference):
    rows = list(map(json.loads, (folder/'playback.jsonl').read_text().splitlines()))
    if rows[0]['stallMs'] != mode:
        raise ValueError('Unexpected stall setting')
    trace = events.pop(rows[0]['pid'])
    origin = bounds(rows, trace, TOL)
    native = None
    if reference:
        native = correlate(rows, (folder/'stderr.log').read_text().splitlines())['details']
        saved = json.loads((folder/'timing.json').read_text())['details']
        # 调度观察器另加 overlapUs，逐字段核对原始 PCM_TIMING 能复算的全部值。
        if len(native) != len(saved) or any(
                recorded[key] != value for row, recorded in zip(native, saved)
                for key, value in row.items()):
            raise ValueError('Native playback trace mismatch')
    phases = gap_phases(rows, trace, TOL, native)
    gaps, controls = project(rows)
    for i, gap in enumerate(gaps):
        if reference:
            gap.update(actualDelayUs=phases[i]['deliveryUs'], nativeUs=native[i]['epochUs'],
                       planned=native[i]['duringPlannedStall'])
            if 'projectedUs' in gap:
                gap['projectionErrorUs'] = gap['actualDelayUs'] - gap['estimatedDelayUs']
    return dict(originUs=origin, controls=len(controls), controlRangeUs=[min(controls), max(controls)],
                gaps=gaps)


def separation(a, b, shift, key):
    delta = b[key] - a[key]
    return [delta + shift[0], delta + shift[1]]


def compare(runs):
    # 固定用原始报告作配对，不能看过投影后改选另一条更接近的报告。
    rows = []
    base = runs[0]
    low, high = base['originUs']
    for gap in base['gaps']:
        for mode in MODES[1:]:
            peer = runs[mode]
            left, right = peer['originUs']
            shift = left-high, right-low
            for other in peer['gaps']:
                delivery = separation(gap, other, shift, 'reportUs')
                if max(map(abs, delivery)) > 200000:
                    continue
                pair = dict(reportUs=gap['reportUs'], peerMs=mode,
                            peerReportUs=other['reportUs'], deliveryUs=delivery)
                if 'projectedUs' in gap and 'projectedUs' in other:
                    pair['projectedUs'] = separation(gap, other, shift, 'projectedUs')
                    if 'actualDelayUs' in gap:
                        pair['nativeDeltaUs'] = other['nativeUs'] - gap['nativeUs']
                        pair['recordedDeliveryDeltaUs'] = (pair['nativeDeltaUs']
                                                           + other['actualDelayUs'] - gap['actualDelayUs'])
                        pair['relativeErrorUs'] = other['projectionErrorUs'] - gap['projectionErrorUs']
                rows.append(pair)
    return rows


def analyze(root):
    historical = load_events(root/'events-us.txt.gz')
    reference = load_events(root/'reference-us.txt.gz')
    result = {}
    for name, pattern in [('timing', '../timing-1440-{}'), ('wake', '../scheduler-wake-3360/{}'),
                          ('historical', '../../2026-12-20/mac-mix-{}')]:
        ref = name != 'historical'
        runs = {ms: run(root/pattern.format(ms), reference if ref else historical, ms, ref)
                for ms in MODES}
        result[name] = dict(runs=runs, pairs=compare(runs))
    if reference or historical:
        raise ValueError('Unused clock trace')
    return result


if __name__ == '__main__':
    print(json.dumps(analyze(Path(sys.argv[1])), indent=2))
