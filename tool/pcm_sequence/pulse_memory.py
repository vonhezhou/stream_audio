"""Sample only the local flutter_tester launched for the private PulseAudio soak."""
import re
import subprocess
from pathlib import Path


def monitor(process, out, footprint):
    pid = None
    log = out / 'flutter.log'
    with (out / 'usage.txt').open('w') as samples:
        while process.poll() is None:
            if pid is None:
                match = re.search(r'\{"completed":\d+,"pid":(\d+),', log.read_text())
                if match:
                    pid = match[1]
            if pid:
                info = subprocess.run(['ps', '-p', pid, '-o', 'etime=,time=,rss=,comm='],
                                      text=True, capture_output=True)
                if info.returncode:
                    break
                elapsed, cpu, rss, command = info.stdout.strip().split(maxsplit=3)
                if Path(command).name != 'flutter_tester':
                    raise ValueError('Unexpected process')
                result = subprocess.run([footprint, pid], text=True, capture_output=True)
                if result.returncode:
                    break
                print(elapsed, cpu, int(rss), int(result.stdout), file=samples, flush=True)
            try:
                process.wait(timeout=10 if pid else 1)
            except subprocess.TimeoutExpired:
                pass
    if process.wait():
        raise RuntimeError(f'Playback failed, see {log}')
    if not (out / 'usage.txt').stat().st_size:
        raise RuntimeError('Missing footprint samples')
