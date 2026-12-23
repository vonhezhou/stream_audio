"""Check pause acknowledgements against a private PulseAudio null sink."""
import argparse
import ctypes as c
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time

from linux_wave import private_server


def load(path):
    lib = c.CDLL(path)
    handle = c.c_void_p
    lib.sa_connect.restype = handle
    lib.sa_play.argtypes = [handle, c.c_int, c.c_int]
    lib.sa_write.argtypes = [handle, c.c_char_p, c.c_int]
    lib.sa_pause.argtypes = [handle, c.c_int]
    lib.sa_collect.argtypes = [handle]
    lib.sa_disconnect.argtypes = [handle]
    lib.sa_disconnect.restype = None
    return lib


def delayed(server, call, delay):
    # 只暂停本进程创建的空输出服务。外部计时器兜底，保证失败时也恢复服务。
    server.send_signal(signal.SIGSTOP)
    try:
        _, status = os.waitpid(server.pid, os.WUNTRACED)
        if not os.WIFSTOPPED(status):
            raise RuntimeError('Server exited before test')
        released = threading.Event()

        def resume():
            released.set()
            server.send_signal(signal.SIGCONT)

        timer = threading.Timer(delay, resume)
        timer.start()
        try:
            start = time.monotonic()
            result = call()
            return dict(status=result, resumed=released.is_set(),
                        elapsedMs=round((time.monotonic() - start) * 1000, 2))
        finally:
            timer.cancel()
            timer.join()
    finally:
        server.send_signal(signal.SIGCONT)


def probe(lib, server, *, short=False):
    play = lib.sa_play_short if short else lib.sa_play
    play.argtypes = lib.sa_play.argtypes

    def connect():
        out = lib.sa_connect()
        if not out or play(out, 48000, 1):
            raise RuntimeError('Cannot open test output')
        return out

    def pactl(*args):
        return subprocess.check_output(['pactl', *args], text=True).strip()

    # 首包前尚无 pa_stream。两次服务操作之间不推进客户端事件循环，
    # 保证查询默认名称时同名替换已完成。
    results = {}
    out = lib.sa_connect()
    if not out:
        raise RuntimeError('Cannot watch default output')
    try:
        other = pactl('load-module', 'module-null-sink', 'sink_name=unrelated')
        pactl('unload-module', other)
        # 等待开流回复，确保无关端点的通知已经过客户端事件循环。
        results['unrelated'] = play(out, 48000, 1)
    finally:
        lib.sa_disconnect(out)

    out = lib.sa_connect()
    if not out:
        raise RuntimeError('Cannot watch replacement')
    try:
        before = pactl('list', 'short', 'sinks').split()[0]
        module, = [line.split()[0] for line in pactl('list', 'short', 'modules').splitlines()
                   if 'module-null-sink' in line and 'sink_name=sequence' in line]
        pactl('unload-module', module)
        pactl('load-module', 'module-null-sink', 'sink_name=sequence',
              'rate=48000', 'channels=2')
        after = pactl('list', 'short', 'sinks').split()[0]
        if before == after or pactl('get-default-sink') != 'sequence':
            raise RuntimeError('Default sink was not replaced under the same name')
        results['sinkIndices'] = [int(before), int(after)]
        results['replaced'] = play(out, 48000, 1)
        results['replacementInputs'] = len(pactl('list', 'short', 'sink-inputs').splitlines())
    finally:
        lib.sa_disconnect(out)

    out = connect()
    try:
        data = bytes(48000)
        if lib.sa_write(out, data, len(data)):
            raise RuntimeError('Write failed')
        played = 0
        deadline = time.monotonic() + 4
        while not played:
            played = lib.sa_collect(out)
            if played < 0 or time.monotonic() > deadline:
                raise RuntimeError('Missing playback progress')
            time.sleep(.002)
        results['pause'] = delayed(server, lambda: lib.sa_pause(out, 1), .06)
        played += lib.sa_collect(out)
        results['pausedBytes'] = played
        time.sleep(.08)
        results['lateBytes'] = lib.sa_collect(out)
        results['resume'] = delayed(server, lambda: lib.sa_pause(out, 0), .06)
        played += results['lateBytes']
        deadline = time.monotonic() + 4
        while played < len(data):
            count = lib.sa_collect(out)
            if count < 0 or time.monotonic() > deadline:
                raise RuntimeError('Failed to drain after resume')
            played += count
            time.sleep(.002)
        results['totalBytes'] = played
        results['stalled'] = delayed(server, lambda: lib.sa_pause(out, 1), 1.5)
    finally:
        lib.sa_disconnect(out)

    pactl('load-module', 'module-null-sink', 'sink_name=other')
    pactl('set-default-sink', 'sequence')
    out = lib.sa_connect()
    if not out:
        raise RuntimeError('Cannot watch default sink change')
    try:
        pactl('set-default-sink', 'other')
        results['beforeFirstFrame'] = play(out, 48000, 1)
        results['staleInputs'] = len(pactl('list', 'short', 'sink-inputs').splitlines())
    finally:
        lib.sa_disconnect(out)

    pactl('set-default-sink', 'sequence')
    out = connect()
    try:
        subprocess.run(['pactl', 'set-default-sink', 'other'], check=True)
        results['route'] = lib.sa_pause(out, 1)
    finally:
        lib.sa_disconnect(out)

    out = connect()
    try:
        results['reopened'] = lib.sa_pause(out, 1)
    finally:
        lib.sa_disconnect(out)
    return results


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('library')
    parser.add_argument('--short', action='store_true', help='Use the short-queue output path')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        with private_server(Path(tmp), tmp) as server:
            report = probe(load(args.library), server, short=args.short)
            print(json.dumps(report, indent=2))
            passed = (all(report[k]['status'] == 0 and report[k]['resumed']
                          for k in ('pause', 'resume'))
                      and 0 < report['pausedBytes'] < 48000 and report['lateBytes'] == 0
                      and report['totalBytes'] == 48000 and report['route'] == -2
                      and report['beforeFirstFrame'] == -2 and report['staleInputs'] == 0
                      and report['replacementInputs'] == 0
                      and report['unrelated'] == 0 and report['replaced'] == -2
                      and report['reopened'] == 0 and report['stalled']['status'] == -3
                      and not report['stalled']['resumed'])
            sys.exit(0 if passed else 1)
