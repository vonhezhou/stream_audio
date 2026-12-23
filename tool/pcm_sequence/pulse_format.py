"""同名、同编号端点在首帧前及暂停期间改变格式，旧数据不可继续提交。"""
import ctypes as c
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from linux_wave import private_server
from pulse_control import load


def pactl(*args):
    return subprocess.check_output(['pactl', *args], text=True).strip()


def sink():
    row, = pactl('list', 'short', 'sinks').splitlines()
    index, name, _, fmt, _ = row.split('\t')
    return int(index), name, fmt


def trial(lib, paused):
    old = lib.sa_connect()
    other = fresh = None
    if not old:
        raise RuntimeError('Missing initial connection')
    try:
        before = sink()
        if paused and (lib.sa_play(old, 44100, 2) or lib.sa_pause(old, 1)):
            raise RuntimeError('Cannot pause initial stream')
        other = lib.sa_connect()
        if not other or lib.sa_play(other, 48000, 2):
            raise RuntimeError('Cannot negotiate alternate rate')
        after = sink()
        if (before[:2] != after[:2] or before[2] != 's16le 2ch 44100Hz' or
                after[2] != 's16le 2ch 48000Hz'):
            raise RuntimeError((before, after))
        negotiated = lib.sa_route_format(other) >> 32
        prior = pactl('list', 'short', 'sink-inputs').splitlines()
        status = lib.sa_pause(old, 0) if paused else lib.sa_play(old, 44100, 2)
        current = pactl('list', 'short', 'sink-inputs').splitlines()
        lib.sa_disconnect(old)
        old = None
        fresh = lib.sa_connect()
        if not fresh or lib.sa_play(fresh, 48000, 2):
            raise RuntimeError('Cannot reopen')
        # 同一输出的普通属性变化不应被当成格式失效。
        pactl('set-sink-volume', 'sequence', '80%')
        pactl('set-sink-volume', 'sequence', '100%')
        data = bytes(9600)
        if lib.sa_write(fresh, data, len(data)):
            raise RuntimeError('Cannot write after reopen')
        returned = 0
        deadline = time.monotonic()+3
        while returned < len(data):
            n = lib.sa_collect(fresh)
            if n < 0 or time.monotonic() >= deadline:
                raise RuntimeError('Reopened stream did not drain')
            returned += n
            time.sleep(.002)
        return dict(paused=paused, before=before, after=after, negotiated=negotiated,
                    status=status, addedInputs=len(current)-len(prior), returned=returned,
                    passed=negotiated == 48000 and status == -2 and len(current) == len(prior)
                    and returned == len(data) and lib.sa_route_format(fresh) >> 32 == 48000)
    finally:
        for handle in (fresh, other, old):
            if handle:
                lib.sa_disconnect(handle)


if __name__ == '__main__':
    lib = load(sys.argv[1])
    lib.sa_route_format.argtypes = [c.c_void_p]
    lib.sa_route_format.restype = c.c_uint64
    rows = []
    for paused in (False, True):
        with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, rate=44100):
            rows.append(trial(lib, paused))
            print(json.dumps(rows[-1]), flush=True)
    sys.exit(int(not all(r['passed'] for r in rows)))
