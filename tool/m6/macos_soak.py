"""Run the Release desktop soak entry and sample the child process every 30 seconds."""
import json
import subprocess
import sys
import time
from pathlib import Path

out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=False)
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
        print(json.dumps(dict(pid=child.pid, elapsedMs=round((time.monotonic()-start)*1000),
                              rssBytes=int(rss)*1024, cpuMs=round((int(minutes)*60+float(seconds))*1000))), file=log, flush=True)
        try:
            child.wait(timeout=30)
        except subprocess.TimeoutExpired:
            pass
    sys.exit(child.returncode)
