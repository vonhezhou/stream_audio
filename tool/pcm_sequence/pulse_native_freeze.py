"""Exercise the Linux C output directly, without a Flutter runner or sound card."""
import argparse
from contextlib import contextmanager
import ctypes as c
import json
from pathlib import Path
import struct
import tempfile
import time

import numpy as np
from linux_wave import private_server, recording
from pulse_control import load
from pulse_freeze import analyze


@contextmanager
def opened(lib, data):
    handle = lib.sa_connect()
    if not handle:
        raise RuntimeError('Cannot connect to private server')
    try:
        if lib.sa_play(handle, 48000, 1) or lib.sa_pause(handle, 1):
            raise RuntimeError('Cannot open paused mono output')
        for start in range(0, len(data), 1920):
            chunk = data[start:start+1920]
            if lib.sa_write(handle, chunk, len(chunk)):
                raise RuntimeError('Cannot prefill output')
        if lib.sa_pause(handle, 0):
            raise RuntimeError('Cannot start playback')
        yield handle
    finally:
        lib.sa_disconnect(handle)


def collect(lib, handle, target):
    end = time.monotonic()+4
    total = 0
    while total < target:
        count = lib.sa_collect(handle)
        if count < 0 or count % 2 or time.monotonic() >= end:
            raise RuntimeError(f'Unexpected device progress: {total}, {count}')
        total += count
        if total < target:
            time.sleep(.002)
    return total


def trial(lib, index, withdraw):
    data = struct.pack('<24000h', *range(1, 24001))
    tail = struct.pack('<h', -15000)*2400 if withdraw else b''
    with opened(lib, data+tail) as handle:
        returned = collect(lib, handle, 8640)
        time.sleep((index*3 % 10)/1000)
        if lib.sa_pause(handle, 1):
            raise RuntimeError('Pause failed')
        count = lib.sa_collect(handle)
        if count < 0 or count % 2:
            raise RuntimeError('Invalid pause progress')
        returned += count
        position = returned*1000000//96000
        prefix = lib.sa_frozen_prefix(handle) if withdraw else 0
        consumed = returned+prefix
        if prefix < 0 or prefix % 2 or not 0 < consumed < len(data):
            raise RuntimeError('Invalid freeze cursor')
        if not withdraw:
            time.sleep(.12)
            if lib.sa_collect(handle) or lib.sa_pause(handle, 0):
                raise RuntimeError('Unexpected pause or resume result')
            returned += collect(lib, handle, len(data)-returned)
    drained = 0
    if withdraw:
        # 复用生产库冻结前缀，仅重交保留段的未消费部分。
        time.sleep(.12)
        with opened(lib, data[consumed:]) as handle:
            drained = collect(lib, handle, len(data)-consumed)
    action = str(withdraw).lower()
    frozen = consumed//2 if withdraw else 'null'
    return (f'PULSE_DEVICE round={index} withdraw={action} returnedBytes={returned} '
            f'prefixBytes={prefix} drainedBytes={drained}\n'
            f'PULSE_FREEZE withdraw={action} positionUs={position} frozen={frozen}\n')


def summary(rows):
    # 每次设备计数在左右声道各出现一次，监听结果则按声道分别统计。
    return dict(rows=len(rows),
                device=sum(r['device']['passed'] for r in rows if r['channel'] == 0),
                monitor=sum(r['monitorPassed'] for r in rows))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('library')
    parser.add_argument('out', type=Path)
    parser.add_argument('--rounds', type=int, default=8)
    parser.add_argument('--no-rewinds', action='store_true')
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error('Expected at least one pair')
    lib = load(args.library)
    lib.sa_frozen_prefix.argtypes = [c.c_void_p]
    out = args.out
    out.mkdir()
    (out/'rounds.txt').write_text(f'{args.rounds}\n')
    (out/'mode.txt').write_text('no-rewinds' if args.no_rewinds else 'default')
    with tempfile.TemporaryDirectory() as tmp, private_server(out, tmp, no_rewinds=args.no_rewinds):
        with recording(out, 'freeze'), (out/'native.log').open('w') as log:
            for index in range(args.rounds):
                for withdraw in (False, True):
                    log.write(trial(lib, index, withdraw))
                    log.flush()
                    time.sleep(.15)
    stereo = np.fromfile(out/'freeze.s16le', '<i2').reshape(-1, 2)
    rows = analyze(stereo, (out/'native.log').read_text(), args.rounds)
    (out/'freeze.json').write_text(json.dumps(rows, indent=2)+'\n')
    print(json.dumps(summary(rows)))
    return all(r['passed'] for r in rows)


if __name__ == '__main__':
    raise SystemExit(0 if main() else 1)
