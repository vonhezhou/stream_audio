"""Compare adjacent MP3 and ADTS converter markers on one system clock."""
from collections import Counter, defaultdict
import gzip
import json
from pathlib import Path
import sys

from sequence_timing import correlate
from converter_clock import gap_phases, load_events, markers


def order(delta, tolerance):
    # 两条日志各允许一次误差，共用同一系统时钟，无需估计 Dart 原点。
    if delta > 2 * tolerance:
        return 'aacFirst'
    if delta < -2 * tolerance:
        return 'noticeFirst'
    return 'uncertain'


def summarize(events, count, gaps, tolerance):
    starts, notices = markers(events, count)
    affected = defaultdict(list)
    for gap in gaps:
        i = gap['segment']
        if not 1 <= i <= count or (gap['codec'] == 'mp3') != (i % 3 == 1):
            raise ValueError('Invalid gap segment or codec')
        if i % 3 == 1:
            affected[i].append(gap)
    rows = []
    totals = {key: Counter() for key in ('startup', 'withGap', 'withoutGap')}
    for i in range(1, count, 3):
        # 首对可在开始播放前同时预取，不能计入后续转换的对照组。
        current = affected.get(i, [])
        group = 'startup' if i == 1 else 'withGap' if current else 'withoutGap'
        delta = notices[i] - starts[i+1]
        status = order(delta, tolerance)
        totals[group][status] += 1
        if group == 'withoutGap' and status == 'noticeFirst':
            continue
        row = dict(segment=i, group=group, order=status,
                   aacStartUs=starts[i+1], mp3NoticeUs=notices[i], deltaUs=delta,
                   gaps=[{k: gap[k] for k in ('playedUs', 'atBoundary',
                         'nextStartRelativeToEmptyUs', 'noticeRelativeToEmptyUs')
                         if k in gap} for gap in current])
        rows.append(row)
    return dict(pairs=count//3, totals=totals, exceptions=rows)


def concurrent(reports, tolerance):
    # 两条轨迹的保守区间必须有正长度的交集。比较同一归档内的不同 PID。
    shared = []
    for key, report in reports.items():
        for other in reports:
            if other <= key:
                continue
            for a in report['exceptions']:
                if a['segment'] == 1 or a['order'] != 'aacFirst':
                    continue
                for b in reports[other]['exceptions']:
                    if b['segment'] == 1 or b['order'] != 'aacFirst':
                        continue
                    low = max(a['aacStartUs'], b['aacStartUs']) + tolerance
                    high = min(a['mp3NoticeUs'], b['mp3NoticeUs']) - tolerance
                    if high > low:
                        shared.append(dict(groups=[key, other], segments=[a['segment'], b['segment']],
                                           gapCounts=[len(a['gaps']), len(b['gaps'])],
                                           commonUs=high-low))
    return shared


def block_order(lines, report):
    # 这批 48 kHz 文件的 MP3 末块为 529 帧。就绪时刻只和同一轮的 PCM 时钟比较。
    tails, heads = [], []
    for line in lines:
        if not line.startswith('PCM_BLOCK '):
            continue
        _, codec, offset, length, ready, _, _ = line.split()
        if codec == 'mp3' and int(offset) + int(length) == 36864:
            if int(length) != 1058:
                raise ValueError('Unexpected MP3 tail')
            tails.append(int(ready))
        if codec == 'adts' and int(offset) == 0:
            heads.append(int(ready))
    if len(tails) != len(heads) or len(tails)*3 != report['batches']:
        raise ValueError('Missing block pair')
    samples = []
    for gap in report['details']:
        index, offset = divmod(gap['positionUs'] - 1, 384000)
        if index % 3:
            continue
        i = index // 3
        samples.append(dict(segment=index+1, playedUs=offset+1,
                            aacReadyAfterEmptyUs=heads[i]-gap['epochUs'],
                            mp3ReadyAfterEmptyUs=tails[i]-gap['epochUs']))
    earlier = [3*i+1 for i, (a, m) in enumerate(zip(heads, tails)) if i and a < m]
    return dict(blocks=report['blocks'], pairs=len(heads), aacReadyFirstAfterStartup=earlier,
                mp3Gaps=samples)


def check_blocks(root):
    results = {}
    for group, runs in [('block-long-1440', ['0', '200', '650']),
                        ('block-stalls', [f'{mode}-{ms}' for mode in ('boundary', 'full')
                                          for ms in (320, 430, 650)])]:
        for run in runs:
            folder = root.parent / group / run
            with gzip.open(folder/'stderr.log.gz', 'rt') as stream:
                lines = stream.read().splitlines()
            events = list(map(json.loads, (folder/'playback.jsonl').read_text().splitlines()))
            report = correlate(events, lines)
            archived = json.loads((folder/'timing.json').read_text())
            def cursors(data):
                return [(d['positionUs'], d['epochUs']) for d in data['details']]
            if (any(archived[key] != report[key] for key in ('gaps', 'blocks', 'batches'))
                    or cursors(archived) != cursors(report)):
                raise ValueError('Mismatched timing archive')
            results[group+'/'+run] = block_order(lines, report)
    return results


def analyze(root, tolerance):
    paths = [('historical', 'events', '../../2026-12-20/mac-mix-{}'),
             ('timing', 'reference', '../timing-1440-{}'),
             ('wake', 'reference', '../scheduler-wake-3360/{}')]
    sources = {name: load_events(root/(name+'-us.txt.gz')) for name in ('events', 'reference')}
    result = dict(toleranceUs=tolerance)
    for name, source, pattern in paths:
        reports = {}
        for ms in (0, 200, 650):
            folder = root / pattern.format(ms)
            records = list(map(json.loads, (folder/'playback.jsonl').read_text().splitlines()))
            head = records[0]
            if head['stallMs'] != ms:
                raise ValueError('Unexpected stall configuration')
            events = sources[source].pop(head['pid'])
            native = None if source == 'events' else json.loads((folder/'timing.json').read_text())['details']
            gaps = gap_phases(records, events, tolerance, native)
            reports[ms] = summarize(events, head['batches'], gaps, tolerance)
        result[name] = dict(runs=reports, coincident=concurrent(reports, tolerance))
    if any(sources.values()):
        raise ValueError('Unused converter records')
    return result


if __name__ == '__main__':
    root = Path(sys.argv[1])
    print(json.dumps(dict(comparisons=[analyze(root, us) for us in (1000, 10000)],
                          blockControls=check_blocks(root)), indent=2))
