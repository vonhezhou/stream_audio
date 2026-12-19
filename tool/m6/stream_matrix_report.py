"""Validate desktop cancellation cycles and continuous playback of three codecs."""
import json
import sys
from pathlib import Path
from statistics import median

from windows_soak_report import require


def summarize(events, resources):
    require(events and events[-1]['phase'] == 'finished', 'Incomplete matrix')
    require(len({r['pid'] for r in events + resources}) == 1, 'Process changed')
    require([r['count'] for r in events if r['phase'] == 'cycles'] == list(range(0, 301, 50)),
            'Missing cancellation cycles')
    require(resources and resources[0]['elapsedMs'] < 30000 and
            all(0 < b['elapsedMs'] - a['elapsedMs'] < 60000 for a, b in zip(resources, resources[1:])),
            'Missing resource samples')
    require(all(a['cpuMs'] <= b['cpuMs'] for a, b in zip(resources, resources[1:])),
            'Process CPU clock moved backwards')
    metrics = (['rssBytes', 'pssBytes', 'threads', 'fds'] if 'rssBytes' in resources[0]
               else ['privateBytes', 'workingSetBytes', 'threads', 'handles'])
    result = {}
    for kind in ['mp3', 'ogg', 'packets']:
        rows = [e for e in events if e.get('kind') == kind]
        require(len(rows) >= 40 and rows[0]['phase'] == 'start' and
                rows[-2]['phase'] == 'drained' and rows[-1]['phase'] == 'disposed',
                f'Incomplete {kind}')
        end = rows[-2]
        target = end['positionUs']
        require((1200024000 <= target <= 1200048000) if kind == 'mp3' else target == 1200000000,
                f'Wrong {kind} position')
        require(all(a['positionUs'] <= b['positionUs'] and a['writes'] <= b['writes']
                    for a, b in zip(rows, rows[1:-1])), 'Nonmonotonic playback')
        require(max(r['maxBufferedUs'] for r in rows[:-1]) <= 500000, 'Buffer overflow')
        require(end['gaps'] == 0, f'Unexpected {kind} underrun')
        # 两个时钟独立起算，去掉每段开头和结尾各一分钟，避开相邻流的资源。
        active = [r for r in resources if rows[0]['elapsedMs'] + 60000 <= r['elapsedMs'] <
                  end['elapsedMs'] - 60000]
        require(len(active) >= 34, 'Insufficient resource samples')
        cpu = (active[-1]['cpuMs'] - active[0]['cpuMs']) / (active[-1]['elapsedMs'] - active[0]['elapsedMs'])
        stats = dict(positionUs=target, gaps=end['gaps'], samples=len(active),
                     cpuPercentOfOneCore=round(cpu*100, 2))
        for key in metrics:
            scale = 2**20 if key.endswith('Bytes') else 1
            values = [r[key]/scale for r in active]
            stats[key.replace('Bytes', 'MiB')] = [round(v, 3) for v in
                (median(values[:10]), median(values[-10:]), min(values), max(values))]
        result[kind] = stats
    require(resources[-1]['elapsedMs'] > events[-2]['elapsedMs'], 'No final sample')
    return result


if __name__ == '__main__':
    root = Path(sys.argv[1])
    def read(name):
        return [json.loads(line) for line in (root/name).read_text().splitlines()]
    print(json.dumps(summarize(read('playback.jsonl'), read('resources.jsonl')), indent=2))
