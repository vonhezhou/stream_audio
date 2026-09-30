#!/usr/bin/env python3
"""Validate Profile reports and print ranges across rounds, without causal claims.

Usage: python3 tool/m6/performance_report.py label=path.json [label=path.json ...]
"""
import json
import sys
from collections import defaultdict
from pathlib import Path


def validate(report):
    if report.get('instrumented') or report.get('nativeTraces'):
        raise ValueError('Instrumented traces must not enter uninstrumented timing comparisons')
    if report['mode'] != 'profile':
        raise ValueError('Expected Profile mode')
    if report['timelineControl']['after']['recordedStreams']:
        raise ValueError('Timeline recording was enabled')
    cases = report['cases']
    if not cases:
        raise ValueError('No measured cases')
    keys = set()
    rounds = defaultdict(set)
    for case in cases:
        kind, chunk = case['kind'], case['chunk']
        key = (kind, chunk, case['round'])
        if key in keys:
            raise ValueError(f'Duplicate case {key}')
        keys.add(key)
        rounds[case['round']].add((kind, chunk))
        assert case['audioUs'] == case['batches'] * 384000
        assert 0 < case['firstPlayingEventUs'] < case['playbackWallUs']
        assert 0 <= case['maxBufferedUs'] <= 500000
        assert case['writeCalls'] == case['writeLatency']['count']
        assert case['processCpuUs'] >= 0
        latency = case['writeLatency']
        assert 0 <= latency['p50Us'] <= latency['p95Us'] <= latency['p99Us'] <= latency['maxUs']
    expected = {('adts', 17), ('adts', 8192), ('aacPackets', 1), ('aacPackets', 9)}
    if any(keys != expected for keys in rounds.values()):
        raise ValueError('Incomplete workload round')


def normalized(report):
    # Early local runs mistakenly labelled current heap counts as cumulative.
    # Strip that interpretation, preserving actual timing and current snapshots.
    report = json.loads(json.dumps(report))
    if 'isolateAllocations' in report:
        report['isolateHeapSnapshots'] = [
            {
                'index': row['index'],
                'allocationCountsAvailable': False,
                'memoryUsage': row['memoryUsage'],
                'topLiveClasses': [
                    {'name': c['class']['name'], 'bytesCurrent': c['bytesCurrent'],
                     'instancesCurrent': c['instancesCurrent']}
                    for c in row['topLiveClasses']
                ],
            }
            for row in report.pop('isolateAllocations')
        ]
        report['normalization'] = 'Removed invalid cumulative-allocation interpretation; current heap snapshots and all case metrics preserved.'
    return report


def summarize(label, report):
    grouped = defaultdict(list)
    for case in report['cases']:
        grouped[(case['kind'], case['chunk'])].append(case)
    print(f'\n{label}\n')
    print('| Input / chunk | Calls per case | Process CPU % (one core) | Write p99 ms | First playing event ms | Buffering transitions |')
    print('| --- | ---: | ---: | ---: | ---: | ---: |')
    for (kind, chunk), rows in grouped.items():
        def span(values):
            return f'{min(values):.2f}–{max(values):.2f}'
        calls = '/'.join(str(x) for x in sorted({r['writeCalls'] for r in rows}))
        cpu = span([r['processCpuPercentOfOneCore'] for r in rows])
        p99 = span([r['writeLatency']['p99Us'] / 1000 for r in rows])
        first = span([r['firstPlayingEventUs'] / 1000 for r in rows])
        underruns = sum(r['bufferingTransitionsAfterPlaying'] for r in rows)
        print(f'| {kind} / {chunk} | {calls} | {cpu} | {p99} | {first} | {underruns} |')


if __name__ == '__main__':
    for argument in sys.argv[1:]:
        label, path = argument.split('=', 1)
        report = normalized(json.loads(Path(path).read_text()))
        validate(report)
        summarize(label, report)
