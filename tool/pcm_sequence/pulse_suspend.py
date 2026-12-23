"""Check deferred resume and old PCM isolation using private PulseAudio sinks."""
import ctypes as c
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time

from linux_wave import private_server, recording
from pulse_control import load


def pactl(*args):
    return subprocess.check_output(['pactl', *args], text=True).strip()


def suspended():
    row, = [line.split() for line in pactl('list', 'short', 'sinks').splitlines()
            if line.split()[1] == 'old']
    return row[-1] == 'SUSPENDED'


def migrate(mode, input_id):
    if mode == 'move':
        pactl('move-sink-input', input_id, 'sequence')
    else:
        pactl('set-default-sink', 'sequence')


def during_resume(lib, handle, mode, timing, input_id):
    callback = c.CFUNCTYPE(None)
    lib.probe_resume.argtypes = [c.c_void_p, c.c_int, callback]
    completed = []

    @callback
    def switch():
        # 限制注入点，避免把其他异步请求误当作临时流创建。
        inputs = pactl('list', 'short', 'sink-inputs').splitlines()
        if len(inputs) != (2 if timing == 'wake' else 1):
            return
        # ctypes 不能直接传播回调异常，只有操作成功才登记。
        migrate(mode, input_id)
        completed.append(mode)

    status = lib.probe_resume(handle, 2 if timing == 'wake' else 1, switch)
    if completed != [mode]:
        raise RuntimeError('Missing migration during resume')
    return status


def drain_trial(lib, mode, late=False):
    lib.probe_drained.argtypes = [c.c_void_p]
    lib.probe_pending_collect.argtypes = [c.c_void_p]
    pactl('load-module', 'module-null-sink', 'sink_name=old', 'rate=48000',
          'channels=2', 'norewinds=true')
    pactl('set-default-sink', 'old')
    data = struct.pack('<h', 9876)*4800
    handle = lib.sa_connect()
    if not handle:
        raise RuntimeError('Cannot connect')
    try:
        if (lib.sa_play(handle, 48000, 1) or lib.sa_write(handle, data, len(data))
                or lib.probe_drained(handle)):
            raise RuntimeError('Cannot drain the original stream')
        if mode in ('lagging', 'corrupt'):
            lib.probe_stale_clock.argtypes = [c.c_void_p]
            lib.probe_append_collect.argtypes = [c.c_void_p, c.c_int]
            if lib.probe_stale_clock(handle) or lib.sa_write(handle, data, len(data)):
                raise RuntimeError('Cannot append on a stale clock')
            first = lib.probe_append_collect(handle, mode == 'corrupt')
            limit = 0 if mode == 'corrupt' else len(data)-2
            total = first
            deadline = time.monotonic()+1
            while total < len(data)*2 and time.monotonic() < deadline:
                delta = lib.sa_collect(handle)
                if delta < 0:
                    raise RuntimeError('Cannot collect after append')
                total += delta
                time.sleep(.002)
            extra = lib.sa_collect(handle)
            return dict(mode=mode, first=first, limit=limit, total=total, extra=extra,
                        passed=0<=first<=limit and total==2*len(data) and extra==0)
        if late:
            lib.probe_stale_clock.argtypes = [c.c_void_p]
            if lib.probe_stale_clock(handle):
                raise RuntimeError('Released PCM on a stale clock or missed refresh')
            deadline = time.monotonic()+1
            result = 0
            while not result and time.monotonic() < deadline:
                result = lib.sa_collect(handle)
                time.sleep(.002)
            if result != len(data) or lib.sa_collect(handle) != 0:
                raise RuntimeError('Missing or duplicate returned audio before EOF')
        if mode == 'default':
            pactl('set-default-sink', 'sequence')
        if late:
            lib.probe_empty_collect.argtypes = [c.c_void_p, c.c_int]
            start = time.monotonic()
            result = lib.probe_empty_collect(handle, mode == 'timeout')
            elapsed = time.monotonic() - start
            expected = {'stable': 0, 'default': -2, 'timeout': -3}[mode]
            return dict(mode=mode, result=result, seconds=elapsed,
                        passed=result == expected)
        pending = lib.probe_pending_collect(handle)
        deadline = time.monotonic()+1
        result = 0
        while not result and time.monotonic() < deadline:
            result = lib.sa_collect(handle)
            time.sleep(.002)
        expected = len(data) if mode == 'stable' else -2
        return dict(mode=mode, pending=pending, result=result,
                    passed=pending == 0 and result == expected)
    finally:
        lib.sa_disconnect(handle)


def freeze_trial(lib, mode, waiting=False):
    lib.sa_frozen_prefix.argtypes = [c.c_void_p]
    pactl('load-module', 'module-null-sink', 'sink_name=old', 'rate=48000',
          'channels=2', 'norewinds=true')
    pactl('set-default-sink', 'old')
    data = struct.pack('<h', 9876)*4800
    handle = lib.sa_connect()
    if not handle:
        raise RuntimeError('Cannot connect')
    try:
        if waiting:
            # 等真实排空已到而控制层还没收到回执，路由复核已无在途查询时切换。
            callback = c.CFUNCTYPE(None)
            lib.probe_delay_ack.argtypes = [c.c_void_p, c.c_int]
            lib.probe_on_held.argtypes = [callback]
            lib.probe_on_held.restype = None
            if lib.sa_play(handle, 48000, 1) or lib.sa_write(handle, data, len(data)):
                raise RuntimeError('Cannot start playback')
            time.sleep(.16)
            if lib.sa_pause(handle, 1) or lib.probe_delay_ack(handle, 350) or lib.sa_collect(handle):
                raise RuntimeError('Cannot prepare held acknowledgement')
            row, = pactl('list', 'short', 'sink-inputs').splitlines()
            switched = []

            @callback
            def change():
                migrate(mode, row.split()[0])
                switched.append(mode)

            lib.probe_on_held(change)
            prefix = lib.sa_frozen_prefix(handle)
            ack = lib.probe_drop_ack()
            return dict(mode=mode, prefix=prefix, switched=switched, ack=ack,
                        passed=prefix == -2 and switched == [mode] and ack == 1)
        if (lib.sa_play(handle, 48000, 1) or lib.sa_pause(handle, 1)
                or lib.sa_write(handle, data, len(data)) or lib.sa_collect(handle)):
            raise RuntimeError('Cannot freeze queued stream')
        # 已暂停时，撤销不会再发暂停命令。让变化发生在最后一次回收与取游标之间。
        row, = pactl('list', 'short', 'sink-inputs').splitlines()
        if mode != 'stable':
            migrate(mode, row.split()[0])
        prefix = lib.sa_frozen_prefix(handle)
        return dict(mode=mode, prefix=prefix, passed=prefix == (0 if mode == 'stable' else -2))
    finally:
        if waiting:
            lib.probe_drop_ack()
        lib.sa_disconnect(handle)


def trial(lib, out, mode, timing='after'):
    pactl('load-module', 'module-null-sink', 'sink_name=old', 'rate=48000',
          'channels=2', 'norewinds=true')
    pactl('set-default-sink', 'old')
    pactl('set-default-source', 'sequence.monitor')
    data = struct.pack('<h', 9876)*4800
    with recording(out, 'target'):
        handle = lib.sa_connect()
        if not handle:
            raise RuntimeError('Cannot connect')
        try:
            if (lib.sa_play(handle, 48000, 1) or lib.sa_pause(handle, 1)
                    or lib.sa_write(handle, data, len(data))):
                raise RuntimeError('Cannot prefill paused stream')
            if mode == 'idle':
                pactl('load-module', 'module-suspend-on-idle', 'timeout=1')
                deadline = time.monotonic()+4
                while not suspended() and time.monotonic() < deadline:
                    time.sleep(.05)
            else:
                pactl('suspend-sink', 'old', '1')
            if not suspended():
                raise RuntimeError('Missing suspended sink')
            row, = pactl('list', 'short', 'sink-inputs').splitlines()
            input_id = row.split()[0]
            if timing == 'before':
                migrate(mode, input_id)
            resume = (during_resume(lib, handle, mode, timing, input_id) if timing in ('during', 'wake')
                      else lib.sa_pause(handle, 0))
            if timing == 'after' and resume:
                raise RuntimeError('Failed suspended resume')
            if not resume:
                row, = pactl('list', 'short', 'sink-inputs').splitlines()
                if row.split()[0] != input_id:
                    raise RuntimeError('Original stream was replaced')
            if mode in ('move', 'default'):
                if timing == 'after':
                    migrate(mode, input_id)
            elif mode in ('resume', 'pause'):
                if mode == 'pause' and lib.sa_pause(handle, 1):
                    raise RuntimeError('Cannot pause pending resume')
                pactl('suspend-sink', 'old', '0')
            # 让服务端独立运行超过已提交的 100 ms，模拟客户端来不及处理 moved。
            time.sleep(.15)
            if mode == 'pause':
                for _ in range(15):
                    if lib.sa_collect(handle):
                        raise RuntimeError('Advanced after explicit pause')
                    time.sleep(.01)
                if lib.sa_pause(handle, 0):
                    raise RuntimeError('Cannot resume after explicit pause')
            total, status = 0, resume
            deadline = time.monotonic()+3
            while not status and total < len(data) and time.monotonic() < deadline:
                count = lib.sa_collect(handle)
                if count < 0:
                    status = count
                    break
                total += count
                time.sleep(.002)
        finally:
            lib.sa_disconnect(handle)
    deadline = time.monotonic()+1
    while pactl('list', 'short', 'sink-inputs'):
        if time.monotonic() >= deadline:
            raise RuntimeError('Playback stream left after disconnect')
        time.sleep(.01)
    raw = (out/'target.s16le').read_bytes()
    if not raw or len(raw) % 4:
        raise RuntimeError('Missing stereo capture')
    moved = mode in ('move', 'default')
    return dict(mode=mode, timing=timing, resume=resume, status=status, returnedBytes=total,
                markerFrames=raw.count(struct.pack('<hh', 9876, 9876)),
                passed=not any(raw) and resume == (0 if timing == 'after' else -2)
                and (status, total) == ((-2, 0) if moved else (0, len(data))))


if __name__ == '__main__':
    lib = load(sys.argv[1])
    results = []
    late = '--late-eof' in sys.argv[2:]
    append = '--append' in sys.argv[2:]
    if append or late or '--drain' in sys.argv[2:]:
        modes = ('stable', 'default', 'timeout') if late else ('stable', 'default')
        for mode in (('lagging', 'corrupt') if append else modes):
            with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
                results.append(drain_trial(lib, mode, late))
        print(json.dumps(results, indent=2))
        sys.exit(0 if all(row['passed'] for row in results) else 1)
    waiting = '--freeze-wait' in sys.argv[2:]
    if waiting or '--freeze' in sys.argv[2:]:
        for mode in (('default', 'move') if waiting else ('stable', 'default', 'move')):
            with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
                results.append(freeze_trial(lib, mode, waiting))
        print(json.dumps(results, indent=2))
        sys.exit(0 if all(row['passed'] for row in results) else 1)
    cases = [(mode, 'after') for mode in ('default', 'move', 'resume', 'pause', 'idle')]
    timings = ['before', 'during', 'wake'] if '--probe' in sys.argv[2:] else ['before']
    cases.extend((mode, timing) for timing in timings for mode in ('default', 'move'))
    for mode, timing in cases:
        with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
            results.append(trial(lib, Path(tmp), mode, timing))
    print(json.dumps(results, indent=2))
    sys.exit(0 if all(row['passed'] for row in results) else 1)
