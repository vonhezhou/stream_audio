"""Run macOS Release short segments, preserving failed processes and raw clocks."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import time

from run_scheduler import launch_piped, observe, save_captures, scheduler
from sequence_timing import correlate
from short_joins import recovery


def run(root, parallel, durations, monitor=False, stagger=False, readers=None):
    app = Path(__file__).resolve().parents[2] / (
        'example/build/macos/Build/Products/Release/'
        'stream_audio_example.app/Contents/MacOS/stream_audio_example')
    policy = os.environ.get('SEQUENCE_DEFER_PAUSE', '4')
    if policy not in ('0', '1', '2', '3', '4'):
        raise ValueError('Invalid SEQUENCE_DEFER_PAUSE')
    root.mkdir(parents=True, exist_ok=False)
    failed = False
    for ms in durations:
        pending = {}
        captures = {}
        host = []
        launches = {}
        modes = ('pcm', 'oggOpus', 'oggOpus') if parallel else ('pcm', 'oggOpus')
        for index, mode in enumerate(modes):
            if index and stagger:
                host.extend(observe(pending.values(), .010, 20000, duration=3))
            path = root / (f'{mode}-{ms}' + ('-peer' if index == 2 else ''))
            path.mkdir()
            env = dict(os.environ, SEQUENCE_MODE=mode, SEQUENCE_SHORT_MS=str(ms),
                       SEQUENCE_DEFER_PAUSE=policy)
            if readers is None:
                with (path/'playback.jsonl').open('w') as out, (path/'stderr.log').open('w') as err:
                    if monitor:
                        launches[path.name] = time.time_ns() // 1000
                    pending[path] = subprocess.Popen([app], stdout=out, stderr=err, env=env)
            else:
                launches[path.name] = time.time_ns() // 1000
                pending[path] = launch_piped([app], env, path, readers, captures)
            if not parallel:
                pending[path].wait()
        if monitor:
            overlap = all(child.poll() is None for child in pending.values())
            (root/f'launches-{ms}.json').write_text(json.dumps(launches)+'\n')
            host.extend(observe(pending.values(), .010, 20000))
            (root/f'observer-{ms}.json').write_text(json.dumps(host)+'\n')
        for path, proc in pending.items():
            rc = proc.wait()
            (path/'exit-code').write_text(f'{rc}\n')
            failed |= rc != 0
            print(path.name, 'exit', rc, flush=True)
        if captures:
            save_captures(root, captures, f'capture-{ms}.json')
        if monitor and not overlap:
            raise RuntimeError('Expected overlapping processes, use a longer build')
        # 防止错误构建产生的普通长播日志被当成短片段结果。
        for path in pending:
            with (path/'playback.jsonl').open() as stream:
                start = json.loads(stream.readline())
            if start['segmentUs'] != ms * 1000 or not path.name.startswith(start['mode'] + '-'):
                raise ValueError(f'Unexpected short build or mode for {path}')
            if monitor:
                events = list(map(json.loads, (path/'playback.jsonl').read_text().splitlines()))
                lines = (path/'stderr.log').read_text().splitlines()
                if start.get('nodeClock'):
                    recovery(lines, int(policy))
                report = correlate(events, lines)
                report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
                (path/'timing.json').write_text(json.dumps(report, indent=2)+'\n')
                failed |= bool(report['gaps'] or report['playbackFailed'])
                failed |= not report.get('node', {}).get('continuous', True)
    return int(failed)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--parallel', action='store_true')
    parser.add_argument('--ms', type=int, choices=(12, 24, 48, 96))
    parser.add_argument('--monitor', action='store_true', help='Observe parallel --short --timing runs')
    parser.add_argument('--stagger', action='store_true', help='Separate launches by 3 s in long monitored runs')
    parser.add_argument('--pipes', action='store_true', help='Drain each child pipe separately before saving logs')
    args = parser.parse_args()
    if args.pipes and not args.monitor:
        parser.error('--pipes requires --monitor')
    if args.stagger and not args.monitor:
        parser.error('--stagger requires --monitor')
    if args.monitor and not args.parallel:
        parser.error('--monitor requires --parallel')
    with ThreadPoolExecutor(max_workers=6) as readers:
        raise SystemExit(run(args.directory, args.parallel, [args.ms] if args.ms else (12, 24, 48, 96),
                             args.monitor, args.stagger, readers if args.pipes else None))
