"""Capture round trips to a dedicated, empty API 33 test emulator."""
import argparse
from pathlib import Path
import subprocess
import time


def sample(device, path, seconds):
    adb = ['adb', '-s', device]
    if (not device.startswith('emulator-') or
            subprocess.check_output(adb+['emu', 'avd', 'name'], text=True).splitlines()[0] != 'sequence_wave'):
        raise ValueError('Expected dedicated sequence_wave emulator')
    with path.open('x') as log, subprocess.Popen(
            adb+['shell', '-T', '/data/local/tmp/clock'], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, text=True) as proc:
        deadline = time.monotonic() + seconds
        index = 0
        while time.monotonic() < deadline:
            start = time.time_ns() // 1000
            proc.stdin.write('.')
            proc.stdin.flush()
            line = proc.stdout.readline()
            end = time.time_ns() // 1000
            if not line:
                raise RuntimeError('Clock terminated early')
            seq, guest = map(int, line.split())
            if seq != index:
                raise ValueError('Clock reply mismatch')
            print(start, guest, end, file=log)
            index += 1
            time.sleep(.01)
        proc.stdin.close()
        if proc.wait():
            raise ValueError('Clock command failed')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('device')
    parser.add_argument('path', type=Path)
    parser.add_argument('--seconds', type=float, default=4)
    args = parser.parse_args()
    sample(args.device, args.path, args.seconds)
