"""Observe one write before the first client poll on a private null sink."""
from pathlib import Path
import json
import ctypes as c
import sys
import tempfile
import time

from linux_wave import private_server, recording
from pulse_control import load


def trial(lib, tmp, polls):
    lib.sa_check.argtypes = [c.c_void_p]
    data = bytes(range(256)) * 15  # 960 stereo frames
    handle = lib.sa_connect()
    if not handle:
        raise RuntimeError('Private server unavailable')
    try:
        if lib.sa_play(handle, 48000, 2):
            raise RuntimeError('Cannot open private output')
        with recording(tmp, 'dispatch'):
            if lib.sa_write(handle, data, len(data)):
                raise RuntimeError('Write failed')
            for _ in range(polls):
                if lib.sa_check(handle):
                    raise RuntimeError('Poll failed')
            # 只读独立 monitor 文件，不推进播放连接的事件循环。
            time.sleep(.2)
            raw = tmp / 'dispatch.s16le'
            before = raw.read_bytes()
            deadline = time.monotonic() + 2
            returned = 0
            while returned < len(data):
                delta = lib.sa_collect(handle)
                if delta < 0 or time.monotonic() >= deadline:
                    raise RuntimeError('No drain acknowledgement')
                returned += delta
                time.sleep(.001)
        full = raw.read_bytes()
        start = full.find(data)
        exact = start >= 0 and not any(full[:start]) and not any(full[start+len(data):])
        result = dict(extraPolls=polls, monitorBytes=len(before), beforePoll=data in before, exact=exact, returned=returned)
        print(json.dumps(result), flush=True)
        return exact and returned == len(data) and result['beforePoll']
    finally:
        lib.sa_disconnect(handle)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as root, private_server(
            Path(root), root, no_rewinds=True, disable_shm=True):
        lib = load(sys.argv[1])
        results = [trial(lib, Path(root), int(n)) for n in (sys.argv[2:] or [0])]
    sys.exit(int(not results or not all(results)))
