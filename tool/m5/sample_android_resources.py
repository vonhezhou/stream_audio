"""Sample only the example process while integration tests run (no logcat)."""
import argparse
import json
import subprocess
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--adb', default='adb')
parser.add_argument('--device', required=True)
parser.add_argument('--samples', type=int, default=30)
parser.add_argument('--interval', type=float, default=5)
args = parser.parse_args()
ADB = args.adb
DEVICE = args.device
PACKAGE = 'dev.streamaudio.stream_audio_example'

def adb(*args):
    return subprocess.run([ADB, '-s', DEVICE, *args], text=True,
                          capture_output=True, timeout=15).stdout.strip()

for _ in range(args.samples):
    pid = adb('shell', 'pidof', PACKAGE)
    if pid.isdigit():
        memory = adb('shell', 'dumpsys', 'meminfo', PACKAGE)
        summary = [line.strip() for line in memory.splitlines()
                   if 'TOTAL PSS:' in line or 'TOTAL RSS:' in line]
        threads = adb('shell', 'ps', '-T', '-p', pid).splitlines()
        print(json.dumps({'time': time.time(), 'pid': pid,
                          'threads': max(0, len(threads) - 1),
                          'memory': summary,
                          'nativeHeap': next((line.strip() for line in memory.splitlines()
                                              if line.strip().startswith('Native Heap') and ':' not in line), None)}), flush=True)
    time.sleep(args.interval)
