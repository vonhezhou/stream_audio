"""Capture Linux sequence output on a private PulseAudio monitor."""
from contextlib import ExitStack, contextmanager
import argparse
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import time

TOOLS = Path(__file__).resolve().parent
ROOT = TOOLS.parents[1]


@contextmanager
def running(command, log, output=subprocess.DEVNULL, *, env=None):
    with log.open('wb') as errors, subprocess.Popen(command, stdout=output, stderr=errors, env=env) as process:
        try:
            yield process
            if process.poll() is not None:
                raise RuntimeError(f'{command[0]} exited early ({process.returncode}), see {log}')
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    raise


def wait_for(process, ready, description):
    deadline = time.monotonic() + 5
    while process.poll() is None:
        if ready():
            return
        if time.monotonic() >= deadline:
            raise TimeoutError(description)
        time.sleep(.05)
    raise RuntimeError(f"{description} ({process.args[0]} exited {process.returncode})")


@contextmanager
def recording(out, name, *, sink='sequence', channels=2, rate=48000):
    raw = out / f'{name}.s16le'
    command = ['parec', f'--device={sink}.monitor', '--raw', '--format=s16le',
               f'--rate={rate}', f'--channels={channels}', '--latency-msec=20']
    with raw.open('wb') as data, running(command, out / f'{name}.log', data) as recorder:
        wait_for(recorder, lambda: raw.stat().st_size > 0, 'Missing monitor pre-roll')
        yield
        # 退出前再收满 200 ms，不能只凭文件存在推断采集覆盖了播放。
        target = raw.stat().st_size + rate // 5 * channels * 2
        wait_for(recorder, lambda: raw.stat().st_size >= target, 'Missing monitor tail')


def host_command(*args):
    if sys.platform == 'linux':
        return ['flutter', 'test', '--no-pub', '-d', 'linux', '-r', 'expanded',
                *args, 'integration_test/pulse_wave_probe.dart']
    # 宿主只替换测试运行器，实际走 PulseSession 和 Linux C 输出。
    sdk = Path(os.environ['FLUTTER_ROOT']) / 'bin/cache'
    library = ROOT / 'build/validation/pcm_sequence/libdesktop_sequence.dylib'
    return [sdk / 'dart-sdk/bin/dart', sdk / 'flutter_tools.snapshot',
            'test', '--no-pub', '-r', 'expanded',
            f'--dart-define=STREAM_AUDIO_DESKTOP_TEST_LIBRARY={library}',
            *args, 'tool/pulse_wave_test.dart']


def capture(out, name, *args):
    with recording(out, name):
        if sys.platform == 'darwin':
            command = host_command(*args[:-1])
        else:
            command = ['flutter', 'test', '--no-pub', '-d', 'linux', '-r', 'expanded', *args]
        subprocess.run(command, cwd=ROOT / 'example', check=True)


@contextmanager
def private_server(out, runtime, *, no_rewinds=False, fixed_rates=False, resampler=None, disable_shm=False, rate=48000):
    socket = Path(runtime) / 'pulse/native'
    cookie = Path(runtime) / 'cookie'
    cookie.write_bytes(os.urandom(256))
    os.environ.update(PULSE_COOKIE=str(cookie), PULSE_RUNTIME_PATH=f'{runtime}/pulse',
                      PULSE_SERVER=f'unix:{socket}', PULSE_STATE_PATH=f'{runtime}/state',
                      PULSE_SINK='sequence', PULSE_SOURCE='sequence.monitor')
    if rate not in (44100, 48000):
        raise ValueError('Unexpected private sink rate')
    sink_args = f'sink_name=sequence format=s16le rate={rate} channels=2'
    if no_rewinds:
        sink_args += ' norewinds=true'
    command = ['pulseaudio', '--daemonize=no', '--exit-idle-time=-1', '-n',
               f'--load=module-native-protocol-unix auth-cookie={cookie}',
               f'--load=module-null-sink {sink_args}']
    if disable_shm:
        command.append('--disable-shm=yes')
    if resampler:
        command.append(f'--resample-method={resampler}')
    # 只给音频服务设置专用运行目录，Linux 图形应用仍需原有的 Wayland 目录。
    env = dict(os.environ, XDG_RUNTIME_DIR=runtime)
    if fixed_rates:
        # 空输出默认会随首条 48 kHz 流切换备选采样率，掩盖目标端点的格式变化。
        config = Path(runtime) / 'daemon.conf'
        config.write_text('default-sample-rate = 44100\nalternate-sample-rate = 44100\n')
        env['PULSE_CONFIG'] = str(config)
    with running(command, out / 'server.log', env=env) as server:
        wait_for(server, socket.is_socket, 'Missing private PulseAudio socket')
        sink = subprocess.check_output(['pactl', 'get-default-sink'], text=True).strip()
        sources = subprocess.check_output(['pactl', 'list', 'short', 'sources'], text=True)
        (out / 'sources.txt').write_text(sources)
        if sink != 'sequence' or not any(
                line.split()[1:2] == ['sequence.monitor'] and f's16le 2ch {rate}Hz' in line
                for line in sources.splitlines()):
            raise RuntimeError(f'Unexpected sink {sink} or monitor format: {sources}')
        yield server


def record(out, runtime, *, no_rewinds=False, bundle=None):
    (out / 'mode.txt').write_text('no-rewinds' if no_rewinds else 'default')
    with private_server(out, runtime, no_rewinds=no_rewinds):
        # 同源对照直接提交到空输出，绕开 Dart、解码器和插件。
        with recording(out, 'direct'):
            for _ in range(2):
                subprocess.run(['pacat', '--playback', '--device=sequence', '--raw',
                                '--format=s16le', '--rate=48000', '--channels=1',
                                '--latency-msec=40', str(out / 'source.raw')], check=True)
        if bundle:
            for name, mode in [('pcm', 'WAVE'), ('decoded', 'DECODED')]:
                with recording(out, name):
                    run_headless(bundle, mode, out/f'{name}-flutter.log')
            return
        capture(out, 'pcm', 'integration_test/sequence_wave_test.dart')
        capture(out, 'decoded', f'--dart-define-from-file={out}/decoded.json',
                'integration_test/decoded_wave_probe.dart')


def headless_command(bundle, mode):
    return [
        bundle/'flutter_tester', '--disable-vm-service', '--enable-checked-mode',
        '--verify-entry-points', '--enable-software-rendering', '--skia-deterministic-rendering',
        '--non-interactive', '--use-test-fonts', '--disable-asset-fonts',
        f'--icu-data-file-path={bundle}/icudtl.dat', f'--flutter-assets-dir={bundle}/assets',
        bundle/f'{mode}.dill',
    ]


def run_headless(bundle, mode, log):
    # flutter_tester 进程退出成功时也检查测试框架的最终结论。
    command = headless_command(bundle, mode)
    env = dict(os.environ, FLUTTER_TEST='true', LD_LIBRARY_PATH=str(bundle))
    with log.open('w') as output:
        subprocess.run(command, cwd=bundle, env=env, stdout=output, stderr=subprocess.STDOUT, check=True)
    text = log.read_text()
    if 'Linux flutter_tester:' not in text or 'All tests passed!' not in text:
        raise RuntimeError(f'Missing successful test result in {log}')


def suite(out, runtime, bundle=None):
    with private_server(out, runtime, fixed_rates=True):
        subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=replacement',
                        'format=s16le', 'rate=44100', 'channels=2'], check=True)
        subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=mono',
                        'format=s16le', 'rate=48000', 'channels=1'], check=True)
        subprocess.run(['pactl', 'set-default-sink', 'sequence'], check=True)
        # 迁入 44.1 kHz 流时，空闲的 sequence 会跟随备选采样率改频。
        # 保持其 monitor 活跃，确保反向切换确实回到 48 kHz。
        monitor = ['parec', '--device=sequence.monitor', '--raw', '--format=s16le',
                   '--rate=48000', '--channels=2', '--latency-msec=20']
        with running(monitor, out/'suite-monitor.log') as recorder:
            def monitoring():
                rows = subprocess.check_output(['pactl', 'list', 'short', 'sources'], text=True)
                return any(row.split()[1:2] == ['sequence.monitor'] and
                           's16le 2ch 48000Hz' in row and row.endswith('RUNNING')
                           for row in rows.splitlines())
            wait_for(recorder, monitoring, 'Missing active 48 kHz monitor')
            if bundle:
                return run_headless(bundle, 'SUITE', out/'flutter.log')
            subprocess.run(host_command('--dart-define=PULSE_SUITE=true'),
                           cwd=ROOT / 'example', check=True)


def freeze(out, runtime, no_rewinds, rounds, bundle=None, three=False):
    if three:
        (out / 'three.txt').write_text('1')
    os.environ['PULSE_FREEZE_THREE'] = '1' if three else '0'
    (out / 'rounds.txt').write_text(f'{rounds}\n')
    (out / 'mode.txt').write_text('no-rewinds' if no_rewinds else 'default')
    with private_server(out, runtime, no_rewinds=no_rewinds), recording(out, 'freeze'):
        if bundle:
            return run_headless(bundle, 'FREEZE', out/'flutter.log')
        command = host_command('--dart-define=PULSE_FREEZE=true',
                               f'--dart-define=PULSE_ROUNDS={rounds}')
        with (out / 'flutter.log').open('w') as log:
            subprocess.run(command, cwd=ROOT / 'example', check=True,
                           stdout=log, stderr=subprocess.STDOUT)


def compare_whole(signal, start, reference, tolerance):
    import numpy as np
    end = start + len(reference)
    if start < 0 or end > len(signal):
        return dict(start=start, complete=False, passed=False)
    delta = np.abs(signal[start:end].astype(float) - reference)
    bad = np.flatnonzero(delta > tolerance)
    return dict(start=start, complete=True, maxError=int(delta.max()), different=len(bad),
                first=int(bad[0]) if len(bad) else None, last=int(bad[-1]) if len(bad) else None,
                passed=len(bad) == 0)


def whole_report(out):
    import numpy as np
    from android_wave import reference
    from decoded_wave import decode
    files = json.loads(json.loads((out / 'decoded.json').read_text())['WAVE_FILES'])
    decoded = [decode(f) for f in files]
    report = {}
    for name in ('direct', 'pcm', 'decoded'):
        data = np.fromfile(out / f'{name}.s16le', '<i2').reshape(-1, 2)
        windows = json.loads((out / f'{name}-report.json').read_text())
        report[name] = []
        for channel, signal in enumerate(data.T):
            if name == 'decoded':
                starts = [row[k][0] for row in windows['channels'][channel]
                          for k in ('first', 'second')]
                refs = decoded
            else:
                starts = [s for s, _ in windows[channel]['6000']['before']]
                refs = [reference()] * 2
            if len(starts) != len(refs):
                raise ValueError('Missing playback')
            # 沿用接缝定位结果，不允许为整段对照另行平移、补齐或裁剪。
            report[name].append([compare_whole(signal, start, ref, int(name == 'decoded'))
                                 for start, ref in zip(starts, refs)])
    return report


def check(out):
    if (out / 'freeze.s16le').exists():
        return subprocess.run([sys.executable, '-B', TOOLS / 'pulse_freeze.py', out]).returncode
    results = []
    for name, args in [('direct', ['android_wave.py']), ('pcm', ['android_wave.py']),
                       ('decoded', ['decoded_wave.py', str(out / 'decoded.json'), '--capture'])]:
        with (out / f'{name}-report.json').open('w') as report:
            result = subprocess.run([sys.executable, '-B', *args, out / f'{name}.s16le'],
                                    cwd=TOOLS, stdout=report)
            results.append(result.returncode)
    if any(results):
        return 1
    whole = whole_report(out)
    (out / 'whole.json').write_text(json.dumps(whole, indent=2) + '\n')
    return int(not all(row['passed'] for pair in whole.values()
                       for channel in pair for row in channel))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--three', action='store_true', help='With --freeze, withdraw each of three PCM inputs')
    parser.add_argument('--freeze', type=int, metavar='ROUNDS', help='Capture pause/withdraw pairs')
    parser.add_argument('--close-probe', type=Path, help='Run a compiled pulse_close.c')
    parser.add_argument('--footprint', type=Path, help='Compiled macos_footprint.c for --soak')
    parser.add_argument('--native-memory', type=Path, help='Compiled pulse_memory_macos.c')
    parser.add_argument('--pcm-control', action='store_true', help='Use 384 ms raw PCM in --soak')
    parser.add_argument('--soak', type=int, metavar='COUNT', help='Play alternating independent files')
    parser.add_argument('--headless', type=Path, help='Precompiled Linux test bundle')
    parser.add_argument('--capture-only', action='store_true', help='Save headless waveforms for offline --check')
    parser.add_argument('--suite', action='store_true', help='Run desktop host integration')
    parser.add_argument('--no-rewinds', action='store_true')
    parser.add_argument('--check', type=Path, help='Analyze existing raw captures only')
    args = parser.parse_args()
    if args.three and args.freeze is None:
        parser.error('--three requires --freeze')
    if args.capture_only and not args.headless:
        parser.error('--capture-only requires --headless')
    if args.headless:
        modes = (args.suite, args.freeze is not None, args.soak is not None, args.capture_only)
        if (sys.platform != 'linux' or sum(modes) > 1
                or args.footprint or args.check or args.native_memory or args.close_probe):
            parser.error('--headless requires Linux and a single playback mode without --footprint')
        args.headless = args.headless.resolve()
    if args.pcm_control and args.soak is None:
        parser.error('--pcm-control requires --soak')
    if args.footprint and (args.soak is None or args.soak <= 30):
        parser.error('--footprint requires --soak with more than 30 requests')
    if args.check:
        sys.exit(check(args.check.resolve()))
    parent = ROOT / 'build/validation/pcm_sequence'
    parent.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix='linux-wave-', dir=parent))
    print(out, flush=True)
    if args.freeze is not None:
        if args.freeze < 1:
            parser.error('--freeze requires a positive pair count')
        with tempfile.TemporaryDirectory() as runtime:
            freeze(out, runtime, args.no_rewinds, args.freeze, args.headless, args.three)
        sys.exit(check(out))
    if args.native_memory:
        # 每次启动继承自己的私有服务地址，两个轮询组不共享音频时钟。
        with ExitStack() as stack:
            probes = []
            for interval in (5, 20):
                target = out / str(interval)
                target.mkdir()
                runtime = stack.enter_context(tempfile.TemporaryDirectory())
                stack.enter_context(private_server(target, runtime))
                log = stack.enter_context((out / f'cycle{interval}.csv').open('w'))
                print('pollMs,playedSeconds,elapsedMs,polls,writes,pendingPolls,'
                      'returnedBytes,rssBytes,footprintBytes,cpuTicks', file=log, flush=True)
                errors = stack.enter_context((target / 'probe.log').open('wb'))
                probes.append(stack.enter_context(subprocess.Popen(
                    [args.native_memory.resolve(), str(interval)], stdout=log, stderr=errors)))
            for proc in probes:
                if proc.wait():
                    raise RuntimeError(f'Native memory probe failed, see {out}')
        sys.exit(0)
    if args.close_probe:
        with tempfile.TemporaryDirectory() as runtime, private_server(out, runtime):
            subprocess.run([args.close_probe.resolve()], check=True)
        sys.exit(0)
    if args.soak is not None:
        if args.soak < 3 or args.soak % 3:
            parser.error('--soak requires a positive multiple of three')
        with tempfile.TemporaryDirectory() as runtime, private_server(out, runtime):
            if args.headless:
                mode = 'PCM' if args.pcm_control else 'SOAK'
                log = out / 'flutter.log'
                run_headless(args.headless, mode, log)
                from pulse_memory_report import linux_rss
                report = linux_rss(log.read_text(), args.pcm_control, args.soak)
                (out/'rss.json').write_text(json.dumps(report, indent=2)+'\n')
                sys.exit(0)
            command = host_command('--dart-define=PULSE_SOAK=true',
                                   f'--dart-define=SOAK_BATCHES={args.soak}',
                                   f'--dart-define=SOAK_FIXTURES={parent.parent}/m6/sequence-fixtures.json',
                                   f'--dart-define=SOAK_PCM={str(args.pcm_control).lower()}')
            with (out / 'flutter.log').open('w') as log:
                with subprocess.Popen(command, cwd=ROOT / 'example',
                                      stdout=log, stderr=subprocess.STDOUT) as proc:
                    if args.footprint:
                        from pulse_memory import monitor
                        monitor(proc, out, args.footprint.resolve())
                    elif proc.wait():
                        raise RuntimeError(f'Playback failed, see {log.name}')
        sys.exit(0)
    if args.suite:
        with tempfile.TemporaryDirectory() as runtime:
            suite(out, runtime, args.headless)
        sys.exit(0)
    if args.headless:
        for name in ('source.raw', 'decoded.json'):
            shutil.copyfile(args.headless/name, out/name)
        with tempfile.TemporaryDirectory() as runtime:
            record(out, runtime, no_rewinds=args.no_rewinds, bundle=args.headless)
        sys.exit(0 if args.capture_only else check(out))
    subprocess.run([sys.executable, '-B', TOOLS / 'decoded_wave.py', out / 'decoded.json'], check=True)
    from android_wave import reference
    reference().astype('<i2').tofile(out / 'source.raw')
    with tempfile.TemporaryDirectory() as runtime:
        record(out, runtime, no_rewinds=args.no_rewinds)
    sys.exit(check(out))
