"""Check a late, short write with no decoder, frame conversion or Flutter runtime."""
import ctypes as c
import json
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import time

from linux_wave import private_server, recording
from pulse_client_sequence import reference, save_failure
from pulse_control import load
from pulse_tail_timing import write


def indices(lib, handle, refresh):
    values = (c.c_int64*4)()
    status = lib.probe_indices(handle, refresh, values)
    if status < 0:
        raise RuntimeError(status)
    return list(values) if not status else None


def trial(lib, tmp, out, data, split, mode):
    cutoff = len(data) - split * 4
    with recording(tmp, 'direct', sink='converted', rate=44100):
        handle = lib.sa_connect()
        if not handle:
            raise RuntimeError('Cannot connect')
        try:
            if lib.sa_play(handle, 44100, 2):
                raise RuntimeError('Cannot open')
            write(lib, handle, data[:cutoff])
            start = time.monotonic()
            total = 0
            pending = None
            trace = []
            while total < len(data):
                n = lib.sa_collect(handle)
                ms = round((time.monotonic()-start)*1000, 2)
                if n < 0 or n % 4 or total+n > len(data) or ms > 3000:
                    raise RuntimeError((n, total, ms))
                total += n
                if len(data)-total < 3000*4:
                    trace.append([ms, total//4])
                if split and pending is None and total >= cutoff-1764*4:
                    pending = (cutoff-total)//4
                    write(lib, handle, data[cutoff:])
                    continue
                if total < len(data):
                    time.sleep(.005)
            prior = indices(lib, handle, False)
            if mode == 'hold':
                time.sleep(.05)
            final = indices(lib, handle, True) if mode == 'refresh' else None
        finally:
            lib.sa_disconnect(handle)
    raw = (tmp/'direct.s16le').read_bytes()
    start = raw.find(data[:256])
    if start < 0 or start%4 or any(raw[:start]):
        raise ValueError('Missing onset')
    end = next(i+4 for i in range(len(raw)-4, -1, -4) if any(raw[i:i+4]))
    actual = raw[start:end]
    result = dict(split=split, mode=mode, prior=prior, final=final, pending=pending, trace=trace,
                  frames=len(actual)//4, prefix=data.startswith(actual),
                  trailing=(len(raw)-end)//4, exact=actual==data)
    passed = result['exact'] and result['trailing'] >= 8820
    if not passed:
        result['artifacts'] = save_failure(out, data, raw, data, result).name
    print(json.dumps(result), flush=True)
    return passed


def main(out):
    lib = load(out/'credit.dylib')
    lib.probe_indices.argtypes = [c.c_void_p,c.c_int,c.POINTER(c.c_int64)]
    data = reference(out,random.Random(127).randbytes(48000*4))[6599*4:]
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp),tmp,no_rewinds=True,fixed_rates=True):
        subprocess.run(['pactl','load-module','module-null-sink','sink_name=converted',
                        'format=s16le','rate=44100','channels=2','norewinds=true'],
                       check=True,stdout=subprocess.DEVNULL)
        subprocess.run(['pactl','set-default-sink','converted'],check=True)
        results = [trial(lib, Path(tmp), out, data, split, mode)
                   for _ in range(6) for split in [0,16]
                   for mode in ('direct','hold','refresh')]
        return int(not all(results))


if __name__ == '__main__':
    sys.exit(main(Path(sys.argv[1]).resolve()))
