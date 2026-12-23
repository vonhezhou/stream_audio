"""Verify independent mixed audio on one continuous PulseAudio monitor timeline."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import select
import subprocess
import tempfile

import numpy as np
from decoded_wave import decode, ffmpeg, ENCODERS
from linux_wave import ROOT, host_command, private_server, running
from pulse_memory import monitor


FRAMES = 18432


def generate(out):
    rng = np.random.default_rng(2400)
    files = {}
    references = []
    for kind, codec in ENCODERS.items():
        samples = np.repeat(rng.integers(-4000, 4000, FRAMES//8), 8).astype('<i2')
        options = ['-write_xing', '0', '-id3v2_version', '0'] if kind == 'mp3' else []
        audio = ffmpeg(samples.tobytes(), '-f', 's16le', '-ar', '48000', '-ac', '1',
                       '-i', 'pipe:0', '-c:a', codec, '-b:a', '96k', *options, '-f', kind)
        if kind != 'ogg':
            # 只在生成独立测试文件时选择完整编码帧数。
            frames = 16 if kind == 'mp3' else 18
            audio = ffmpeg(audio, '-i', 'pipe:0', '-c:a', 'copy', '-frames:a', str(frames),
                           *options, '-f', kind)
        encoded = base64.b64encode(audio).decode()
        files[kind.upper()] = encoded
        ref = decode(dict(audio=encoded))
        if len(ref) != FRAMES or np.max(np.abs(ref)) < 100:
            raise ValueError(f'Unexpected {kind} reference, {len(ref)} frames')
        references.append(ref.astype(np.int32))
    (out / 'signals.json').write_text(json.dumps(files))
    return np.concatenate(references)


class Timeline:
    def __init__(self, reference, count):
        self.ref = reference
        self.total = FRAMES*count
        self.seen = 0
        self.start = None
        self.bad = [0, 0]
        self.maximum = [0, 0]
        self.first = None
        # 仅以首个明显非零样本定位整条时间线，阈值避开允许的 ±1 量化差。
        for threshold in range(64, 1024):
            i = int(np.flatnonzero(np.abs(reference) > threshold)[0])
            if np.all(np.abs(reference[:i]) < threshold) and abs(reference[i]) > threshold+1:
                self.threshold, self.lead = threshold, i
                break
        else:
            raise ValueError('Missing unambiguous start')
        self.pending = np.empty((0, 2), dtype=np.int32)

    def add(self, block):
        if self.start is None:
            block = np.concatenate((self.pending, block))
            hits = np.flatnonzero(np.abs(block[:, 0]) > self.threshold)
            if not len(hits):
                if len(block) > self.lead:
                    old = block[:len(block)-self.lead]
                    if np.any(old):
                        raise ValueError('Non-silent prefix')
                    self.seen += len(old)
                    block = block[len(old):]
                self.pending = block.copy()
                return
            offset = int(hits[0])-self.lead
            if offset < 0 or np.any(block[:offset]):
                raise ValueError('Truncated start or unexpected prefix')
            self.start = self.seen + offset
            self.seen = 0
            block = block[offset:]
        pos = self.seen + np.arange(len(block))
        expected = np.where(pos < self.total, self.ref[pos % len(self.ref)], 0)
        diff = np.abs(block - expected[:, None])
        bad = diff > (pos < self.total)[:, None]
        if np.any(bad) and self.first is None:
            i, ch = np.argwhere(bad)[0]
            self.first = dict(frame=int(pos[i]), channel=int(ch),
                              expected=int(expected[i]), actual=int(block[i, ch]))
        for ch in range(2):
            self.bad[ch] += int(bad[:, ch].sum())
            self.maximum[ch] = max(self.maximum[ch], int(diff[:, ch].max(initial=0)))
        self.seen += len(block)

    def report(self):
        return dict(start=self.start, frames=self.total, covered=self.seen,
                    different=self.bad, maxError=self.maximum, first=self.first,
                    passed=self.start is not None and self.seen >= self.total and self.first is None)


def run(out, count, footprint):
    timeline = Timeline(generate(out), count)
    command = host_command('--dart-define=PULSE_SOAK=true', f'--dart-define=SOAK_BATCHES={count}',
                           f'--dart-define=SOAK_SIGNALS={out}/signals.json')

    def play():
        with (out / 'flutter.log').open('w') as log, subprocess.Popen(
                command, cwd=ROOT/'example', stdout=log, stderr=subprocess.STDOUT) as process:
            if footprint:
                monitor(process, out, footprint)
            elif process.wait():
                raise RuntimeError(f'Playback failed, see {log.name}')

    with tempfile.TemporaryDirectory() as tmp, private_server(out, tmp, no_rewinds=True):
        report = capture_timeline(out, timeline, play)
    (out / 'signal-report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(report)
    return report['passed']


def capture_timeline(out, timeline, play):
    # 调用方独占私有空输出，首个回采块就绪后才启动播放。
    recorder = ['parec', '--device=sequence.monitor', '--raw', '--format=s16le',
                '--rate=48000', '--channels=2', '--latency-msec=20']
    with ThreadPoolExecutor(1) as pool, running(recorder, out/'monitor.log', subprocess.PIPE) as rec:
        task = None
        tail = 0
        pending = b''
        while tail < 38400:
            if not select.select([rec.stdout], [], [], 5)[0]:
                raise TimeoutError('Monitor did not deliver data')
            data = os.read(rec.stdout.fileno(), 65536)
            if not data:
                raise RuntimeError('Monitor closed')
            if task is None:
                task = pool.submit(play)
            elif task.done():
                task.result()
                tail += len(data)
            data = pending + data
            take = len(data)//4*4
            pending = data[take:]
            if take:
                timeline.add(np.frombuffer(data[:take], '<i2').reshape(-1, 2).astype(np.int32))
    return timeline.report()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('count', type=int)
    parser.add_argument('--footprint', type=Path)
    args = parser.parse_args()
    if args.count < 3 or args.count % 3 or (args.footprint and args.count <= 30):
        parser.error('Expected complete three-file cycles, over 30 requests with --footprint')
    target = Path(tempfile.mkdtemp(prefix='pulse-signal-', dir=ROOT/'build/validation/pcm_sequence'))
    print(target, flush=True)
    raise SystemExit(0 if run(target, args.count, args.footprint) else 1)
