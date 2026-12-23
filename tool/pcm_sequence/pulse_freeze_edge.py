"""Compare the frozen cursor with numbered frames consumed before a withdrawal."""
import argparse
import ctypes as c
import json
import os
from pathlib import Path
import struct
import tempfile
import time

from linux_wave import private_server, recording
from pulse_control import load


def trial(lib, tmp, rate, stall, delay, callback):
    frames = rate//10
    pcm = b''.join(struct.pack('<hh', i, -i) for i in range(1, frames+1))
    with recording(tmp, 'edge', rate=rate):
        handle = lib.sa_connect()
        if not handle:
            raise RuntimeError('Connection failed')
        try:
            if lib.sa_play(handle, rate, 2) or lib.sa_write(handle, pcm, len(pcm)):
                raise RuntimeError('Cannot submit numbered frames')
            # 在首次 collect 前让设备继续读取，覆盖待恢复段仍有软件缓冲的情况。
            time.sleep(stall/1000)
            if lib.sa_pause(handle, 1):
                raise RuntimeError('Cannot pause')
            # 即使服务端已读完，也不能在没有排空确认时直接使用末端。
            early = lib.sa_frozen_prefix(handle)
            if callback and lib.probe_delay_ack(handle, callback):
                raise RuntimeError('Cannot start deferred drain')
            credit = lib.sa_collect(handle)
            begin = time.monotonic_ns()
            prefix = lib.sa_frozen_prefix(handle)
            elapsed = (time.monotonic_ns()-begin)//1000
            timeout = max(delay, callback) > 250 and stall > 100
            if timeout and (prefix != -3 or elapsed < 249999):
                raise RuntimeError(f'Expected 250 ms timeout, got {prefix} after {elapsed} us')
            if (early < 0 or early%4 or credit < 0 or credit%4 or
                    (not timeout and (prefix < 0 or prefix%4 or credit+prefix > len(pcm)))):
                raise RuntimeError(f'Invalid freeze: {credit}, {prefix}')
        finally:
            if callback:
                ack = lib.probe_drop_ack()
            lib.sa_disconnect(handle)
    raw = (tmp/'edge.s16le').read_bytes()
    start = raw.find(pcm[:32])
    end = next((i+4 for i in range(len(raw)-4,-1,-4) if any(raw[i:i+4])), 0)
    count = (end-start)//4
    exact = (start>=0 and start%4==0 and not any(raw[:start]) and
             raw[start:end]==pcm[:count*4] and len(raw)-end >= rate//5*4)
    cursor = (credit+prefix)//4 if prefix >= 0 else None
    if stall > 100:
        valid = count == frames and early == 0 and (timeout or cursor == count)
    else:
        valid = 0 < count < frames and early == count*4 and cursor == count
    result = dict(rate=rate, stallMs=stall, frames=frames, credit=credit//4,
                  beforeDrain=early//4, cursor=cursor, captured=count, exact=exact,
                  freezeUs=elapsed, status=min(0, prefix), passed=exact and valid)
    if callback:
        result.update(callbackMs=callback, received=ack>0, delivered=ack==2)
        result['passed'] &= ack == (0 if stall < 100 else 1 if timeout else 2)
    if delay:
        rows = [line.split() for line in (tmp/'server.trace').read_text().splitlines()]
        start, = [int(row[1]) for row in rows if row[0]=='K']
        stamps = sorted((int(t)-start, k) for k,t,_,_ in rows
                        if k in 'KJNGOLT' and int(t)>=start)
        result.update(delayMs=delay, serverUs=stamps)
        hold = [t for t,k in stamps if k in 'JN']
        if stall > 100:
            result['passed'] &= (len(hold)==2 and hold[1]-hold[0]>=delay*1000 and
                                 (timeout or any(k=='G' for _,k in stamps)))
        elif hold:
            result['passed'] = False
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('library')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--callback-ms', type=int, choices=(25,350), default=0)
    group.add_argument('--delay-ms', type=int, choices=(25,350), default=0)
    args = parser.parse_args()
    lib = load(args.library)
    lib.sa_frozen_prefix.argtypes = [c.c_void_p]
    if args.callback_ms:
        lib.probe_delay_ack.argtypes = [c.c_void_p, c.c_int]
    results = []
    for rate in (48000,44100):
        for stall in (45,160):
            with tempfile.TemporaryDirectory() as d:
                tmp = Path(d)
                if args.delay_ms:
                    os.environ['SA_PRIVATE_TIMES'] = str(tmp/'server.trace')
                with private_server(tmp, d, rate=rate, no_rewinds=True,
                                    fixed_rates=rate==44100, disable_shm=True):
                    row = trial(lib, tmp, rate, stall, args.delay_ms, args.callback_ms)
                print(json.dumps(row), flush=True)
                results.append(row['passed'])
    return int(not all(results))


if __name__=='__main__':
    raise SystemExit(main())
