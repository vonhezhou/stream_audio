"""Measure private null-sink startup latency, with and without the Linux adapter."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

from linux_wave import private_server
from pulse_control import load


def idle_latency():
    data = subprocess.check_output(['pactl', 'list', 'sinks'], text=True,
                                   env=dict(os.environ, LC_ALL='C'))
    match = re.search(r'Latency:\s+(\d+) usec, configured (\d+) usec', data)
    if not match or data.count('Name: sequence\n') != 1:
        raise ValueError('Missing private sink latency')
    return dict(idleUs=int(match[1]), configuredUs=int(match[2]))


def adapter(lib, data):
    output = lib.sa_connect()
    if not output:
        raise RuntimeError('Connection failed')
    try:
        if lib.sa_play(output, 48000, 1):
            raise RuntimeError('Cannot open stream')
        start = time.monotonic()
        for i in range(0, len(data), 1920):
            block = data[i:i+1920]
            if lib.sa_write(output, block, len(block)):
                raise RuntimeError('Submission failed')
        played = 0
        first = None
        while played < len(data):
            count = lib.sa_collect(output)
            elapsed = time.monotonic() - start
            if count < 0 or count % 2 or played + count > len(data) or elapsed > 5:
                raise RuntimeError('Invalid progress')
            if count and first is None:
                first = round(elapsed*1000, 2)
            played += count
            if played < len(data):
                time.sleep(.005)
        return dict(firstCollectMs=first, drainedBytes=played)
    finally:
        lib.sa_disconnect(output)


def measure(lib, mode, delay):
    data = bytes(384*48*2)
    with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp):
        time.sleep(delay)
        result = dict(mode=mode, delayMs=round(delay*1000), **idle_latency())
        start = time.monotonic()
        if mode == 'pacat':
            subprocess.run(['pacat', '--playback', '--device=sequence', '--raw',
                            '--format=s16le', '--rate=48000', '--channels=1',
                            '--latency-msec=40'], input=data, timeout=5, check=True)
        else:
            result.update(adapter(lib, data))
        result['totalMs'] = round((time.monotonic()-start)*1000, 2)
        return result


if __name__ == '__main__':
    library = load(sys.argv[1])
    for delay in (0, .5, 1, 1.5, 2):
        for mode in ('linux', 'pacat'):
            print(json.dumps(measure(library, mode, delay)), flush=True)
