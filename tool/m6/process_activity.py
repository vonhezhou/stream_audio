"""Check cumulative task CPU counters during fine-timing playback."""
import gzip


def plateaus(rows, pid, start, end, *, minimum_us=20000):
    # 只接受连续密采样覆盖的区间。读数起止之间以及观察器自身的停顿均不计入。
    result = dict(unchanged=[], userUnchanged=[])
    previous = None
    first = {}
    maximum = {}
    last = None
    longest = count = 0
    for row in rows:
        owner, begin, finish, user, system = map(int, row.split())
        if owner != pid or begin > finish or min(user, system) < 0:
            raise ValueError('Invalid activity sample')
        if previous:
            gap = finish - previous[1]
            if begin < previous[1] or user < previous[2] or system < previous[3]:
                raise ValueError('Activity clock or counter regression')
            if previous[1] <= end and finish >= start:
                longest = max(longest, gap)
        last = min(end, begin)
        for key, spans in result.items():
            if (not previous or gap > 5000 or user != previous[2]
                    or (key == 'unchanged' and system != previous[3])):
                first[key] = max(start, finish)
            # 独立记录全播放期最大值，不按系统报告时间挑选窗口。
            span = maximum.get(key)
            if last > first[key] and (span is None or last - first[key] > span[1] - span[0]):
                maximum[key] = [first[key], last]
            if last - first[key] >= minimum_us:
                if spans and spans[-1][0] == first[key]:
                    spans[-1][1] = last
                else:
                    spans.append([first[key], last])
        previous = (begin, finish, user, system)
        if not count and finish > start:
            raise ValueError('Missing playback start')
        count += 1
    if not count or last != end or end <= start:
        raise ValueError('Incomplete playback coverage')
    return dict(samples=count, maxIntervalUs=longest, longest=maximum, **result)


def sample_file(directory):
    path = directory/'activity.log'
    return path.open() if path.exists() else gzip.open(str(path)+'.gz', 'rt')


def activity(directory, pid, lines, delays):
    start, = [int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')]
    end = max(int(l.split()[4]) for l in lines if l.startswith('PCM_RENDER '))
    with sample_file(directory) as source:
        report = plateaus(source, pid, start, end)
    for key, name in [('unchanged', 'overlapUs'), ('userUnchanged', 'userOverlapUs')]:
        report[name] = [
            {queue: max([0] + [min(b, stop) - max(a, begin) for begin, stop in intervals])
             for queue, intervals in delays.items()}
            for a, b in report[key]]
    return report


def progress_inside(rows, start, end):
    """Compare only reads wholly inside a peer's unchanged CPU interval."""
    inside = [(a, b, user) for _, a, b, user, _ in rows if start <= a and b <= end]
    if len(inside) < 2:
        raise ValueError('Insufficient peer activity samples')
    longest = max(inside[0][1] - start, end - inside[-1][0],
                  max(right[1] - left[1] for left, right in zip(inside, inside[1:])))
    if longest > 5000:
        raise ValueError('Incomplete peer activity coverage')
    return dict(samples=len(inside), maxIntervalUs=longest,
                advances=sum(right[2] > left[2] for left, right in zip(inside, inside[1:])))


def compare_peers(directories):
    """Keep shared node host time separate from the CPU sampler's wall clock."""
    from sequence_timing import correlate, read_trace

    captures, losses, intervals, counters = [], [], {}, {}
    for directory in directories:
        events, lines = read_trace(directory)
        pid = events[0]['pid']
        if pid in counters:
            raise ValueError('Repeated playback process')
        report = correlate(events, lines)
        if report['playbackFailed'] or not report.get('node', {}).get('contentSpanUs'):
            raise ValueError('Expected completed playback and timed node capture')
        node = report['node']
        if (node.get('missingPrefixFrames') or node['unobservedFrames'] or report['gaps']
                or node['changes'] != len(node.get('replacements', []))):
            raise ValueError('Peer comparison requires complete capture without supply gaps')
        captures.append(node['contentSpanUs'])
        sample = activity(directory, pid, lines, report['fineDelays'])
        with sample_file(directory) as source:
            counters[pid] = [tuple(map(int, row.split())) for row in source]
        for loss in node.get('replacements', []):
            losses.append(dict(pid=pid, frames=loss['frames'], hostSpanUs=loss['hostSpanUs']))
            intervals[pid] = sample['longest']['userUnchanged']

    if len(captures) < 2:
        raise ValueError('Expected simultaneous playback processes')
    start, end = max(a for a, _ in captures), min(b for _, b in captures)
    if start >= end or any(not start <= r['hostSpanUs'][0] < r['hostSpanUs'][1] <= end
                           for r in losses):
        raise ValueError('Missing common playback coverage')
    windows = []
    for pid, (a, b) in sorted(intervals.items(), key=lambda item: item[1]):
        peers = {peer: progress_inside(rows, a, b) for peer, rows in counters.items()}
        windows.append(dict(pid=pid, epochSpanUs=[a, b], progress=peers))
    return dict(sharedHostSpanUs=[start, end], losses=sorted(losses, key=lambda r: r['hostSpanUs']),
                windows=windows)


if __name__ == '__main__':
    import json
    from pathlib import Path
    import sys

    result = compare_peers(map(Path, sys.argv[1:]))
    print(json.dumps(result, indent=2))
    if result['losses']:
        sys.exit('Node frames missing. Peer comparisons are diagnostic only.')
