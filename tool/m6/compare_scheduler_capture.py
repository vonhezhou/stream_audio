"""Verify matching long-run diagnostics and align slow writes with queue activity."""
import gzip
import json
from pathlib import Path
import sys

from run_scheduler import CAPTURE_LIMIT, scheduler
from sequence_timing import correlate, read_trace, timed_writes


def write_intervals(events, lines):
    # 必须先按通道顺序核验整条轨迹。重复内容位置不代表同一条消息。
    sent = [line for line in lines if line.startswith('PCM_SEND ')]
    deliveries = [row for row in events if row['phase'] == 'delivery']
    if len(set(sent)) != len(sent) or len(sent) != len(deliveries):
        raise ValueError('Ambiguous send or missing delivery')
    by_send = dict(zip(sent, deliveries))
    # admittedUs 是快照时最新一次写入，可能没有采到中间的写入。
    admits = {int(line.split()[5]) for line in lines if line.startswith('PCM_TIMING ')}
    spans = []
    for begin, end, source in timed_writes(lines):
        if end-begin < 20000:
            continue
        span = dict(beginUs=begin, endUs=end, durationUs=end-begin, source=source.split()[0],
                    witnessedAdmissionsUs=sorted(t for t in admits if begin < t < end))
        if source in by_send:
            event = by_send[source]
            if int(source.split()[4]) > begin:
                raise ValueError('Write before sink returned')
            span.update(positionUs=event['positionUs'],
                        handlerReturnMinusBeginUs=event['returnedUs']-begin,
                        listenerMinusEndUs=event['listenUs']-end,
                        handlerToListenerUs=event['listenUs']-event['returnedUs'])
        spans.append(span)
    return spans


def window_intervals(report, lines):
    encodes = report['windowEncodeUs']
    pending = report.get('windowDeliveryUs', [])
    if len(encodes) != len(pending) or any(b != c for (_, b), (c, _) in zip(encodes, pending)):
        raise ValueError('Missing or mismatched window delivery')
    stalls = [(w['startUs'], w['endUs']) for w in report.get('observedStalls', [])]
    # 计时器延后期间可能仍有 PCM 转发和事件发送。只统计严格位于区间内的时间点。
    activity = sorted(int(t) for line in lines if line.startswith(('PCM_BLOCK ', 'PCM_SEND '))
                      for t in line.split()[-2:])
    delays = []
    for line in lines:
        if not line.startswith('PCM_DELAY main '):
            continue
        start, end = map(int, line.split()[2:])

        def overlaps(spans):
            return [min(end, b) - max(start, a) for a, b in spans if min(end, b) > max(start, a)]

        points = [t for t in activity if start < t < end]
        delays.append(dict(startUs=start, endUs=end, stallOverlapsUs=overlaps(stalls),
                           encodeOverlapsUs=overlaps(encodes), pendingOverlapsUs=overlaps(pending),
                           activityPoints=len(points), gaps=sum(start <= d['epochUs'] < end
                                                               for d in report['details'])))
    return dict(encodesUs=encodes, pendingUs=pending, mainIntervals=delays)


def raw_size(path):
    if path.exists():
        return path.stat().st_size
    with gzip.open(str(path)+'.gz', 'rb') as source:
        return sum(len(data) for data in iter(lambda: source.read(65536), b''))


def analyze(root, pipes, *, requests=1440):
    host = json.loads((root/'observer.json').read_text())
    sizes, reports, active = {}, {}, []
    for mode in (0, 200, 650):
        folder = root/str(mode)
        for name in ('stderr.log', 'playback.jsonl'):
            sizes[f'{mode}/{name}'] = raw_size(folder/name)
        events, lines = read_trace(folder)
        head = events[0]
        if (head['mode'] != 'decoded' or head['batches'] != requests or head['stallMs'] != mode
                or not head.get('deliveryTiming') or head['segmentUs'] != 384000):
            raise ValueError('Unexpected timing build')
        report = correlate(events, lines)
        if len(report.get('observedStalls', [])) != (len(range(3, requests, 160)) if mode else 0):
            raise ValueError('Unexpected injection count')
        played, = [int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')]
        drained, = [e['epochUs'] for e in events if e['phase'] == 'drained']
        active.append((played, drained))
        report['scheduler'] = scheduler(report['details'], lines, host)
        if report != json.loads((folder/'timing.json').read_text()):
            raise ValueError('Mismatched archived report')
        rc = int((folder/'exit-code').read_text())
        if rc != int(report['playbackFailed']):
            raise ValueError('Mismatched playback exit')
        delivery = report['delivery']
        boundaries = delivery['boundaries']
        reports[mode] = dict(pid=head['pid'], exitCode=rc, gaps=report['gaps'],
            injectedGaps=sum(g['duringObservedStall'] for g in report['details']),
            blocks=report['blocks'], snapshots=delivery['snapshots'],
            writesAtLeast1ms=delivery.get('slowWrites', 0),
            maxTimedWriteUs=delivery.get('maxWriteUs'),
            writesAtLeast20ms=write_intervals(events, lines),
            maxListenerWaitUs=delivery['maxima']['toListenerUs'],
            outsideCount=boundaries['outsideCount'],
            maxOutsideHandoffUs=boundaries['outsideMaxima']['nativeToSubmitUs'])
        if 'windowEncodeUs' in report:
            reports[mode]['windowTiming'] = window_intervals(report, lines)
    overlap = min(b for a, b in active) - max(a for a, b in active)
    if overlap <= 0 or len({r['pid'] for r in reports.values()}) != len(reports):
        raise ValueError('Expected three overlapping sample processes')
    if pipes:
        if sizes != json.loads((root/'capture.json').read_text()) or max(sizes.values()) > CAPTURE_LIMIT:
            raise ValueError('Truncated or over-budget pipe capture')
    elif (root/'capture.json').exists():
        raise ValueError('Expected direct file capture')
    command = root / 'command-exit.txt'
    if command.exists() and int(command.read_text()) != int(any(
            r['exitCode'] or r['gaps'] for r in reports.values())):
        raise ValueError('Mismatched scheduler exit')
    return dict(commonPlaybackUs=overlap, streamBytes=sizes, reports=reports)


if __name__ == '__main__':
    print(json.dumps(dict(files=analyze(Path(sys.argv[1]), False),
                          pipes=analyze(Path(sys.argv[2]), True)), indent=2))
