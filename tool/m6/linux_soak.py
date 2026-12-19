"""在 Linux 外部采样 Release 长播进程，输出 M6 报告所需的两份 JSONL。"""
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
import time


CLOCKS = list(Path('/sys/devices/system/cpu').glob('cpu[0-9]*/cpufreq/scaling_cur_freq'))


def switches(pid):
    # DartWorker 可被回收重建，只对相邻采样都存在的线程计差。
    counts = {}
    for path in Path(f'/proc/{pid}/task').glob('*/status'):
        try:
            fields = dict(line.split(':', 1) for line in path.read_text().splitlines())
        except (ProcessLookupError, FileNotFoundError):
            continue
        name = fields['Name'].strip()
        if name in ('DartWorker', 'dart:io EventHa'):
            counts[(path.parent.name, name)] = int(fields['voluntary_ctxt_switches'])
    return counts


def heap_sample(lines):
    # 仅保存主堆的汇总值。映射大小、大页和驻留量可以独立变化。
    totals = {'Size': 0, 'Rss': 0, 'AnonHugePages': 0}
    in_heap = False
    for line in lines:
        if not line.split(None, 1)[0].endswith(':'):
            in_heap = line.rstrip().endswith('[heap]')
        elif in_heap:
            key, _, value = line.partition(':')
            if key in totals:
                totals[key] += int(value.split()[0]) * 1024
    return {'heap' + key + 'Bytes': value for key, value in totals.items()}


def sample(proc, started, ticks_per_second, previous):
    root = Path('/proc') / str(proc.pid)
    # comm 可包含空格和括号。其后的第一个字段是 state（字段 3）。
    fields = (root / 'stat').read_text().rsplit(')', 1)[1].split()
    memory = {}
    for line in (root / 'smaps_rollup').read_text().splitlines():
        key, _, value = line.partition(':')
        if key in ('Rss', 'Pss', 'Anonymous', 'AnonHugePages'):
            memory[key[0].lower() + key[1:] + 'Bytes'] = int(value.split()[0]) * 1024
    row = dict(pid=proc.pid, elapsedMs=round((time.monotonic() - started) * 1000),
                cpuMs=(int(fields[11]) + int(fields[12])) * 1000 / ticks_per_second,
                threads=int(fields[17]), fds=len(list((root / 'fd').iterdir())), **memory)
    now = switches(proc.pid)
    for thread, key in [('DartWorker', 'workerSwitches'), ('dart:io EventHa', 'ioSwitches')]:
        row[key] = sum(value - previous[k] for k, value in now.items()
                       if k in previous and k[1] == thread)
    previous.clear()
    previous.update(now)
    if CLOCKS:
        row['medianKHz'] = median(int(path.read_text()) for path in CLOCKS)
    return row


def main():
    app = Path('example/build/linux/x64/release/bundle/stream_audio_example').resolve(strict=True)
    output = Path(sys.argv[1])
    output.mkdir(parents=True, exist_ok=False)
    ticks = os.sysconf('SC_CLK_TCK')
    with (output / 'resources.jsonl').open('x') as log, (output / 'runner.log').open('x') as runner:
        started = time.monotonic()
        child = subprocess.Popen([app], cwd=output, stdout=runner, stderr=subprocess.STDOUT)
        previous = {}
        try:
            while child.poll() is None:
                row = sample(child, started, ticks, previous)
                with Path(f'/proc/{child.pid}/smaps').open() as maps:
                    row.update(heap_sample(maps))
                print(json.dumps(row), file=log, flush=True)
                try:
                    return child.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    pass
            return child.returncode
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait()


if __name__ == '__main__':
    sys.exit(main())
