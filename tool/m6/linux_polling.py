"""短时诊断。读取同一设备的频率、进程 CPU 和 Dart 线程主动切换，独立于正式长播。"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import time

from linux_soak import CLOCKS, sample


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--load-core', type=int, help='可选，指定另一物理核作短时单线程负载')
    args = parser.parse_args()
    if args.load_core is not None and args.load_core not in os.sched_getaffinity(0):
        parser.error('CPU 不可用')
    command = [args.binary.resolve()]
    if args.load_core is not None:
        cores = Path('/sys/devices/system/cpu')
        topology = cores / f'cpu{args.load_core}/topology/thread_siblings'
        mask = int(topology.read_text().replace(',', ''), 16)
        available = sorted(i for i in os.sched_getaffinity(0) if not mask & (1 << i))
        if not available:
            parser.error('没有独立于负载的物理核')
        command = ['taskset', '-c', ','.join(map(str, available)), *command]
    if not CLOCKS:
        parser.error('找不到 cpufreq 读数')
    ticks = os.sysconf('SC_CLK_TCK')
    args.output.mkdir(parents=True, exist_ok=False)
    with (args.output / 'polling.jsonl').open('x') as log, (args.output / 'runner.log').open('x') as runner:
        start = time.monotonic()
        child = subprocess.Popen(command, cwd=args.output, stdout=runner,
                                 stderr=subprocess.STDOUT)
        load = None
        previous = {}
        try:
            for second in range(0, 271, 5):
                time.sleep(max(0, start + second - time.monotonic()))
                if child.poll() is not None:
                    raise RuntimeError(f'诊断播放提前退出，返回码 {child.returncode}')
                row = sample(child, start, ticks, previous)
                row['loadCore'] = args.load_core if load else None
                print(json.dumps(row), file=log, flush=True)
                # 只在诊断开关下施加 30 秒负载，观察系统调频响应，不写 governor。
                if args.load_core is not None and second == 180:
                    load = subprocess.Popen(['taskset', '-c', str(args.load_core), 'python3',
                                             '-c', 'import time; end=time.monotonic()+30\nwhile time.monotonic()<end: pass'])
                elif load and second == 210:
                    if load.wait() != 0:
                        raise RuntimeError('单核负载异常退出')
                    load = None
        finally:
            if load and load.poll() is None:
                load.terminate()
                load.wait()
            if child.poll() is None:
                child.terminate()
                child.wait()


if __name__ == '__main__':
    main()
