"""在 macOS 上采样同一条离线输出，比较逐帧和整块交付短尾。"""
from contextlib import ExitStack
import os
from pathlib import Path
from statistics import median
import subprocess
import time


ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / 'build/validation/pcm_sequence/offline'


def report(path):
    samples = [int(row.split(',')[1]) for row in path.read_text().splitlines()]
    n = len(samples)
    if n < 5:
        raise ValueError(f'Insufficient samples in {path}')
    windows = [median(samples[n*i//5:n*(i+1)//5]) for i in range(5)]
    print(path.name, 'samples', n, 'peakBytes', max(samples), 'medians', windows)


def environment():
    return {k: v for k, v in os.environ.items() if not k.startswith('OFFLINE_')}


def measure(chunk):
    env = environment()
    env.update(OFFLINE_RATE='24000', OFFLINE_REFILL='1', OFFLINE_PULL='1',
               OFFLINE_CHUNK=str(chunk), OFFLINE_CYCLES='24000')
    path = OUT / f'cycles{chunk}.csv'
    log = path.with_suffix('.log')
    with path.open('w') as csv, log.open('w') as output:
        start = time.monotonic()
        with subprocess.Popen([OUT / 'probe'], env=env, stdout=output,
                              stderr=subprocess.STDOUT) as process:
            while process.poll() is None:
                result = subprocess.run([OUT / 'footprint', str(process.pid)], capture_output=True)
                if result.returncode:
                    if process.poll() is None:
                        process.terminate()
                        raise RuntimeError('Failed to sample playback process')
                    break
                print(f'{time.monotonic()-start:.4f},{int(result.stdout)}', file=csv, flush=True)
                time.sleep(0.1)
    if process.returncode or 'cycles=24000 frames=27458184 ' not in log.read_text():
        raise RuntimeError(f'Playback failed, see {log}')
    report(path)


def fragmented():
    # 仅在两组内存对照结束后启动，避免干扰单进程采样。
    jobs = {}
    with ExitStack() as stack:
        for size in (3, 7, 479):
            env = environment()
            env.update(OFFLINE_RATE='48000', OFFLINE_REFILL='1', OFFLINE_PULL='1',
                       OFFLINE_CHUNK=str(size), OFFLINE_CYCLES='1200')
            log = OUT / f'fragmented{size}.log'
            output = stack.enter_context(log.open('w'))
            jobs[log] = stack.enter_context(subprocess.Popen(
                [OUT / 'probe'], env=env, stdout=output, stderr=subprocess.STDOUT))
        overlap = all(job.poll() is None for job in jobs.values())
    for log, job in jobs.items():
        if job.returncode or 'cycles=1200 frames=1374984 ' not in log.read_text():
            raise RuntimeError(f'Fragmented playback failed, see {log}')
        print(log.name, 'PASS')
    if not overlap:
        raise RuntimeError('Fragmented probes did not overlap')


if __name__ == '__main__':
    subprocess.run(['sh', 'tool/pcm_sequence/check_macos.sh', '--offline'], cwd=ROOT,
                   env={**environment(), 'OFFLINE_REFILL': '0'}, check=True)
    subprocess.run(['cc', 'tool/m6/macos_footprint.c', '-o', OUT / 'footprint'], cwd=ROOT, check=True)
    control = subprocess.run([OUT / 'probe'], env={**environment(), 'OFFLINE_REFILL': '1',
                             'OFFLINE_CYCLES': '2', 'OFFLINE_CHUNK': '480', 'OFFLINE_REPLAY': '1'},
                             capture_output=True, text=True)
    if control.returncode != 1 or 'FAIL absoluteFrame=3328 left=2185.0 right=1.0' not in control.stdout:
        raise RuntimeError(f'Replay control failed: {control}')
    print('PASS replay detected at frame 3328')
    for size in (4, 480):
        measure(size)
    fragmented()
