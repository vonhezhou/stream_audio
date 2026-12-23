"""Compare one continuous 48→44.1 kHz conversion with a duration-limited reference."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

from linux_wave import private_server, recording
from pulse_control import load
from pulse_tail_timing import drain, write


def convert(program, data, block, mode, stats=None):
    proc = subprocess.run([program, str(block), mode], input=data, capture_output=True, check=True)
    if stats is not None:
        first, lag, before = map(int, proc.stderr.split())
        stats.update(firstOutputAt=first or None, peakPendingSource=lag, beforeEof=before)
    return proc.stdout


def source(frames):
    # 左右声道相反。每个 1151 帧接缝两侧都有标记，末帧独立保留。
    pcm = bytearray(frames * 4)
    for i in range(1151, frames, 1151):
        struct.pack_into('<hhhh', pcm, (i-1)*4, -9000, 9000, 7000, -7000)
    struct.pack_into('<hh', pcm, (frames-1)*4, 16000, -16000)
    return bytes(pcm)


def check(program, frames):
    data = source(frames)
    size = ((frames * 147 + 159) // 160) * 4
    # 两份延长输入均让转换器在正常写入中交付目标区间，舍去时长之外的样本。
    ref, longer = [convert(program, data + bytes(pad*4), 4096, 'flush')[:size]
                   for pad in (256, 512)]
    if len(ref) != size or ref != longer or not any(ref[-4:]):
        raise ValueError(f'Invalid reference for {frames} frames')
    flushed = convert(program, data, 960, 'flush')
    stats = {}
    for block in (1, 17, 960, 1151, 4096):
        result = convert(program, data, block, 'bounded', stats if block == 1 else None)
        if result != ref:
            raise ValueError(f'Conversion mismatch: frames={frames}, block={block}')
    parts = b''.join(convert(program, data[i:i+4604], 1151, 'bounded')
                     for i in range(0, len(data), 4604))
    print(json.dumps(dict(source=frames, target=size//4, flush=len(flushed)//4,
                          flushMatches=flushed == ref, splitFrames=len(parts)//4,
                          splitMatches=parts == ref, blocks=5, **stats)), flush=True)
    return result


def capture(lib, data, method):
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp), tmp, no_rewinds=True, fixed_rates=True, resampler=method):
        subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=converted',
                        'format=s16le', 'rate=44100', 'channels=2', 'norewinds=true'],
                       check=True, stdout=subprocess.DEVNULL)
        subprocess.run(['pactl', 'set-default-sink', 'converted'], check=True)
        with recording(Path(tmp), 'client', sink='converted', rate=44100):
            handle = lib.sa_connect()
            if not handle:
                raise RuntimeError('Cannot connect')
            try:
                if lib.sa_play(handle, 44100, 2):
                    raise RuntimeError('Cannot open')
                write(lib, handle, data)
                drain(lib, handle, len(data))
            finally:
                lib.sa_disconnect(handle)
        raw = (Path(tmp)/'client.s16le').read_bytes()
        if not raw or len(raw) % 4:
            raise ValueError('Partial or empty capture')
        # 只对齐第一个非零帧，检查其后的全部帧和尾随静音。
        def first(buf):
            return next(i for i in range(0, len(buf), 4) if any(buf[i:i+4]))
        start = first(raw) - first(data)
        if (start < 0 or raw[start:start+len(data)] != data or any(raw[start+len(data):])
                or len(raw) - start - len(data) < 44100 * 4 // 5):
            raise ValueError(f'Playback mismatch for {method}')
        print(json.dumps(dict(method=method, matchedFrames=len(data)//4,
                              trailingFrames=(len(raw)-start-len(data))//4)), flush=True)


if __name__ == '__main__':
    program, library = sys.argv[1:]
    for n in (1, 2, 16, 32, 48, 3456, 3457, 48001):
        audio = check(program, n)
        if n == 3456:
            sample = audio
    for method in ('auto', 'speex-float-0', 'speex-float-1', 'speex-float-2'):
        capture(load(library), sample, method)
