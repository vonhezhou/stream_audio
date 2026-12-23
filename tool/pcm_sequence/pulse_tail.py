"""用独立 pacat 输入检查私有空输出上的末帧脉冲。"""
import json
from pathlib import Path
import struct
import subprocess
import tempfile

from linux_wave import private_server, recording


def response(raw):
    if not raw or len(raw) % 4:
        raise ValueError('Missing or partial stereo frame')
    samples = []
    for left, right in struct.iter_unpack('<hh', raw):
        if left != right:
            raise ValueError('Asymmetric impulse response')
        samples.append(left)
    # 没有非零帧也是待测结果。保留响应内部的零交叉。
    start = next((i for i, v in enumerate(samples) if v), len(samples))
    end = next((i for i in range(len(samples), 0, -1) if samples[i-1]), 0)
    return samples[start:end]


def compare(plain, padded, longer):
    if not padded or padded != longer or padded[:len(plain)] != plain:
        raise ValueError('Incomplete or inconsistent impulse control')
    return dict(plain=plain, padded=padded, peak=max(map(abs, plain), default=0),
                paddedPeak=max(map(abs, padded)), complete=plain == padded)


def main():
    complete = True
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp), tmp, no_rewinds=True, fixed_rates=True):
        subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=converted',
                        'format=s16le', 'rate=44100', 'channels=2', 'norewinds=true'], check=True)
        for sink, rate in [('sequence', 48000), ('converted', 44100)]:
            for distance in (0, 11, 23):
                captures = []
                for pad in (0, 32, 64):
                    data = bytearray((3456+pad)*4)
                    struct.pack_into('<hh', data, (3455-distance)*4, 16000, 16000)
                    with recording(Path(tmp), 'probe', sink=sink, rate=rate):
                        sinks = subprocess.check_output(['pactl', 'list', 'short', 'sinks'], text=True)
                        formats = {r[1]: r[3] for r in (line.split('\t') for line in sinks.splitlines())}
                        if formats[sink] != f's16le 2ch {rate}Hz':
                            raise ValueError(formats)
                        subprocess.run(['pacat', '--playback', f'--device={sink}', '--raw',
                                        '--format=s16le', '--rate=48000', '--channels=2',
                                        '--latency-msec=40'], input=data, check=True)
                    captures.append(response((Path(tmp)/'probe.s16le').read_bytes()))
                result = compare(*captures)
                if rate == 48000 and any(c != [16000] for c in captures):
                    raise ValueError('Native-rate control lost the impulse')
                complete = complete and result['complete']
                print(json.dumps(dict(rate=rate, framesAfterImpulse=distance, **result)), flush=True)

    return int(not complete)


if __name__ == '__main__':
    raise SystemExit(main())
