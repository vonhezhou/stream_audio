"""Run the Release desktop soak entry and sample the child process every 30 seconds."""
import json
import os
import subprocess
import sys
import time
from pathlib import Path

def capture_memory(pid, label):
    # 只保留进程汇总，避免记录无关映射路径。诊断失败不打断播放或 RSS 采样。
    with (out / 'diagnostics.txt').open('a') as report:
        print(label, file=report)
        try:
            data = subprocess.run(['vmmap', '-summary', str(pid)], text=True,
                                  capture_output=True, timeout=10, check=True)
            in_zones = False
            for line in data.stdout.splitlines():
                if line.startswith('MALLOC ZONE'):
                    in_zones = True
                if line.startswith(('Date/Time:', 'Launch Time:', 'Physical footprint:', 'MALLOC ZONE')):
                    print(line, file=report)
                if in_zones and line.startswith('TOTAL '):
                    print(line, file=report)
                    break
        except subprocess.SubprocessError as error:
            print(error, file=report)


checkpoints = [300, 1800, 3540] if '--vmmap' in sys.argv else []
disposed = False
out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=False)
footprint = out / 'macos_footprint'
if '--footprint' in sys.argv:
    subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(__file__).with_name('macos_footprint.c')),
                    '-o', str(footprint)], check=True)
app = 'example/build/macos/Build/Products/Release/stream_audio_example.app/Contents/MacOS/stream_audio_example'
with (out/'stdout.log').open('w') as stdout, (out/'stderr.log').open('w') as stderr, (out/'resources.jsonl').open('w') as log:
    start = time.monotonic()
    child = subprocess.Popen([app], stdout=stdout, stderr=stderr)
    while child.poll() is None:
        data = subprocess.run(['ps', '-o', 'rss=,time=', '-p', str(child.pid)], text=True, capture_output=True)
        if data.returncode and child.poll() is not None:
            break
        data.check_returncode()
        rss, cpu = data.stdout.split()
        minutes, seconds = cpu.split(':')
        sample = dict(pid=child.pid, elapsedMs=round((time.monotonic()-start)*1000),
                      rssBytes=int(rss)*1024, cpuMs=round((int(minutes)*60+float(seconds))*1000))
        if '--footprint' in sys.argv:
            value = subprocess.run([str(footprint), str(child.pid)], text=True, capture_output=True)
            sample['footprintBytes'] = int(value.stdout) if value.returncode == 0 else None
            sample['load1m'] = round(os.getloadavg()[0], 2)
        print(json.dumps(sample), file=log, flush=True)
        if checkpoints and time.monotonic() - start >= checkpoints[0]:
            capture_memory(child.pid, f'{checkpoints.pop(0) // 60} min')
        if '--vmmap' in sys.argv and not disposed and '"phase":"disposed"' in (out / 'stdout.log').read_text():
            capture_memory(child.pid, 'disposed')
            disposed = True
        try:
            child.wait(timeout=30)
        except subprocess.TimeoutExpired:
            pass
    sys.exit(child.returncode)
