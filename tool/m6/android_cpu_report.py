"""复核 Redmi 480 批 Release 短测，只统计同一进程 30–180 秒窗口。"""
import json
import sys
from pathlib import Path


def summarize(directory):
    def read(name):
        return [json.loads(s) for s in (directory / name).read_text().splitlines()]

    events = read('playback.jsonl')
    samples = read('resources.jsonl')
    if (len({s['pid'] for s in samples + events}) != 1 or
            [e['phase'] for e in events] != ['start'] + ['playing'] * 6 +
            ['eof', 'drained', 'disposed', 'finished']):
        raise ValueError('运行不完整或进程已切换')
    end = events[-3]
    if (events[0]['platform'] != 'android' or events[0]['bytesPerBatch'] != 99 or
            events[0]['batches'] != 480 or end['writes'] != 480 or
            end['positionUs'] != 184320000 or end['bufferedUs'] != 0 or
            end['outcome'] != 'completed' or end['maxBufferedUs'] > 500000 or end['gaps']):
        raise ValueError('负载不匹配或播放异常')
    if len(samples) != 8 or any(abs(s['elapsedMs'] - 30000 * i) > 1000
                                for i, s in enumerate(samples)):
        raise ValueError('采样窗口不完整')
    first, last = samples[1], samples[6]
    duration = last['elapsedMs'] - first['elapsedMs']
    # Redmi getconf CLK_TCK = 100。只对比贯穿窗口的固定线程，名称在 Linux 上截断。
    result = {'process': round((last['cpuMs'] - first['cpuMs']) * 100 / duration, 3)}
    for name in ['stream-audio-co', 'MediaCodec_loop', 'stream-audio-pa',
                 'stream-audio-1', 'io_example.soak']:
        delta = last['threadTicks'][name] - first['threadTicks'][name]
        if delta < 0:
            raise ValueError(f'{name} 累计时间倒退')
        result[name] = round(delta * 1000 / duration, 3)
    return result


if __name__ == '__main__':
    for path in sys.argv[1:]:
        print(path, json.dumps(summarize(Path(path))))
