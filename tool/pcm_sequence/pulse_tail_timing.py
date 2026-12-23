"""Compare tail delivery before and after PulseAudio drain on a private sink."""
from contextlib import contextmanager
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time

from linux_wave import private_server, recording
from pulse_control import load
from pulse_tail import response


@contextmanager
def output(lib):
    handle = lib.sa_connect()
    if not handle:
        raise RuntimeError('Private service unavailable')
    try:
        if lib.sa_play(handle, 48000, 2):
            raise RuntimeError('Open failed')
        yield handle
    finally:
        lib.sa_disconnect(handle)


def write(lib, handle, data):
    for start in range(0, len(data), 3840):
        block = data[start:start+3840]
        if lib.sa_write(handle, block, len(block)):
            raise RuntimeError('Write failed')


def drain(lib, handle, target):
    deadline = time.monotonic() + 4
    total = 0
    while total < target:
        count = lib.sa_collect(handle)
        if count < 0 or count % 4 or time.monotonic() > deadline:
            raise RuntimeError(f'Invalid progress: {count} after {total} of {target}')
        total += count
        if total < target:
            time.sleep(.002)
    if total != target:
        raise RuntimeError('Returned more bytes than submitted')
    return total


def play(lib, data, mode):
    # 前置脉冲固定录音起点。只有独立对照改变尾部，原流长度始终单独记账。
    padding = bytes(4 * int(mode[5:])) if mode.startswith('early') else bytes(4 * 64)
    with output(lib) as handle:
        write(lib, handle, data)
        if mode.startswith('early'):
            write(lib, handle, padding)
            return [drain(lib, handle, len(data)+len(padding))]
        counts = [drain(lib, handle, len(data))]
        if mode == 'idle':
            # 排空后保留同一个流，不通过追加数据推动重采样器。
            time.sleep(.2)
            if lib.sa_collect(handle) != 0:
                raise RuntimeError('Unexpected progress while idle')
            return counts
        if mode == 'plain':
            return counts
        if mode in ('late', 'late20'):
            if mode == 'late20':
                time.sleep(.020)
            write(lib, handle, padding)
            return counts + [drain(lib, handle, len(padding))]
    if mode != 'reopen':
        raise ValueError(mode)
    with output(lib) as replacement:
        write(lib, replacement, padding)
        return counts + [drain(lib, replacement, len(padding))]


def inspect(reference, signal):
    if not reference or not signal:
        raise ValueError('Missing marker')
    first = next((i for i, (a, b) in enumerate(zip(reference, signal)) if a != b),
                 min(len(reference), len(signal)))
    if first < len(reference)//2:
        raise ValueError('Initial marker or intervening silence changed')
    # 只有多出的区间全为零，且随后每个样本都匹配，才判为整段尾部迟到。
    extra = len(signal) - len(reference)
    delay = None
    if (extra > 0 and first < len(reference) and not any(signal[first:first+extra])
            and signal[first+extra:] == reference[first:]):
        delay = extra
    return dict(delayedFrames=delay, frames=len(signal), equal=reference == signal, matchingPrefix=first,
                tailPeak=max(map(abs, signal[len(reference)//2:]), default=0),
                tail=[(i, v) for i, v in enumerate(signal) if i >= len(reference)//2 and v])


def main(lib, resampler=None):
    data = bytearray(3456*4)
    struct.pack_into('<hh', data, 480*4, -12000, -12000)
    struct.pack_into('<hh', data, 3455*4, 16000, 16000)
    data = bytes(data)
    complete = True
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp), tmp, no_rewinds=True, fixed_rates=True, resampler=resampler):
        subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=converted',
                        'format=s16le', 'rate=44100', 'channels=2', 'norewinds=true'], check=True,
                       stdout=subprocess.DEVNULL)
        for sink, rate in [('sequence', 48000), ('converted', 44100)]:
            subprocess.run(['pactl', 'set-default-sink', sink], check=True)
            if resampler and rate == 48000:
                continue
            # 32 帧对部分重采样配置不足，保留这个差异，另用 128 和 64 帧互验。
            modes = ['early128', 'early64', 'early32', 'plain']
            if not resampler:
                modes += ['idle', 'late', 'late20', 'reopen']
            for mode in modes:
                with recording(Path(tmp), 'probe', sink=sink, rate=rate):
                    sinks = subprocess.check_output(['pactl', 'list', 'short', 'sinks'], text=True)
                    formats = {r[1]: r[3] for r in (line.split('\t') for line in sinks.splitlines())}
                    if formats[sink] != f's16le 2ch {rate}Hz':
                        raise ValueError(formats)
                    counts = play(lib, data, mode)
                signal = response((Path(tmp)/'probe.s16le').read_bytes())
                if mode == 'early128':
                    reference = signal
                    if not any(signal[len(signal)//2:]) or len(signal) < 2000:
                        raise ValueError('Missing reference tail')
                    if rate == 48000 and signal != [-12000]+[0]*2974+[16000]:
                        raise ValueError('Native reference changed')
                result = inspect(reference, signal)
                if mode == 'early64' and not result['equal']:
                    raise ValueError('Early controls disagree')
                complete = complete and result['equal']
                print(json.dumps(dict(resampler=resampler, rate=rate, mode=mode, drainedBytes=counts, **result)), flush=True)
    return int(not complete)


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument('library')
    parser.add_argument('--resampler', choices=['speex-float-0', 'speex-float-1', 'speex-float-2'])
    args = parser.parse_args()
    raise SystemExit(main(load(args.library), args.resampler))
