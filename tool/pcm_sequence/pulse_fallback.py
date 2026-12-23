"""Linux 插件回退到服务端转换时，比较原始末帧与独立补零参考。"""
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

from linux_wave import private_server, recording, ROOT
from pulse_production import runner
from pulse_tail import response, compare
from pulse_tail_timing import inspect


def diagnose(samples, controls):
    # 独立连续写入的两份延长参考必须完全一致。只标记能逐点还原的单段延迟。
    baseline = compare(*controls)
    reference = baseline['padded']
    if len(samples) != 3:
        raise ValueError('Expected plain and two extended captures')
    extended = []
    for signal in samples[1:]:
        details = inspect(reference, signal)
        if not details['equal'] and details['delayedFrames'] is None:
            raise ValueError('Extended signal changed beyond a single gap')
        extended.append(dict(prefix=details['matchingPrefix'], gap=details['delayedFrames']))
    return dict(control=baseline, samePlain=samples[0] == baseline['plain'],
                extended=extended, exact=all(s == reference for s in samples))


def impulse(channels, pad):
    return bytes(159 * channels * 2) + struct.pack('<h', 16000) * channels + bytes(pad * channels * 2)


def continuous(tmp, target):
    controls = []
    for pad in (0, 64, 128):
        with recording(tmp, 'continuous', sink='converted', rate=target):
            subprocess.run(['pacat', '--playback', '--device=converted', '--raw',
                            '--format=s16le', '--rate=48000', '--channels=2',
                            '--latency-msec=40'], input=impulse(2, pad), check=True, timeout=10)
        controls.append(response((tmp/'continuous.s16le').read_bytes()))
    return controls


def capture(tmp, rate, channels, capacity, target, pad):
    env = dict(os.environ, CLIENT_ROOT=str(tmp), CLIENT_FILES='last.pcm',
               CLIENT_RATE=str(rate), CLIENT_CHANNELS=str(channels),
               CLIENT_CAPACITY_US=str(capacity) if capacity else '')
    source = impulse(channels, pad)
    (tmp/'last.pcm').write_bytes(source)
    with recording(tmp, 'capture', sink='converted', rate=target):
        sinks = subprocess.check_output(['pactl', 'list', 'short', 'sinks'], text=True)
        formats = {s[1]: s[3] for s in (line.split('\t') for line in sinks.splitlines())}
        if formats.get('converted') != f's16le 2ch {target}Hz':
            raise ValueError(formats)
        command = runner(env, ROOT/'build/validation/pcm_sequence')
        result = subprocess.run(command, cwd=ROOT/'example', env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=45)
        if result.returncode or 'All tests passed!' not in result.stdout:
            raise RuntimeError(result.stdout[-1600:])
    if (tmp/'expected.pcm').read_bytes() != source:
        raise ValueError('Source changed before playback')
    return response((tmp/'capture.s16le').read_bytes())


def main():
    passed = True
    for target, cases in [(48000, [(48000, 2, 750)]),
                          (44100, [(48000, 2, 750)])]:
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as runtime:
            tmp = Path(root)
            with private_server(tmp, runtime, no_rewinds=True, fixed_rates=target == 44100):
                subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=converted',
                                'format=s16le', f'rate={target}', 'channels=2', 'norewinds=true'],
                               check=True, stdout=subprocess.DEVNULL)
                subprocess.run(['pactl', 'set-default-sink', 'converted'], check=True)
                os.environ['PULSE_SINK'] = 'converted'
                for rate, channels, capacity in cases:
                    samples = [capture(tmp, rate, channels, capacity, target, pad)
                               for pad in (0, 64, 128)]
                    info = dict(rate=rate, channels=channels, capacityUs=capacity, target=target)
                    try:
                        result = compare(*samples)
                    except ValueError as error:
                        result = dict(complete=False, error=str(error), captures=samples)
                    if target == rate and samples != [[16000]] * 3:
                        raise ValueError('Native control lost the impulse')
                    if target != rate:
                        result['diagnostic'] = diagnose(samples, continuous(tmp, target))
                        result['complete'] &= result['diagnostic']['exact']
                    print(json.dumps(dict(**info, **result)), flush=True)
                    passed &= result['complete']
    return int(not passed)


if __name__ == '__main__':
    sys.exit(main())
