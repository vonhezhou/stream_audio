"""Compare real sequence playback and destructive withdrawal to the offline reference."""
import itertools
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

from linux_wave import ROOT, private_server, recording
from pulse_client_tail import convert


def reference(out, data):
    target = ((len(data)//4*147+159)//160)*4
    return convert(out/'client', data + bytes(256*4), 4096, 'flush')[:target]


def save_failure(out, data, raw, expected, result):
    # 只保留失败的合成样本。独立目录避免多次采集互相覆盖。
    directory = Path(tempfile.mkdtemp(prefix='sequence-failure-', dir=out))
    (directory/'source.s16le').write_bytes(data)
    (directory/'monitor.s16le').write_bytes(raw)
    (directory/'expected.s16le').write_bytes(expected)
    (directory/'result.json').write_text(json.dumps(result, indent=2))
    return directory


def trial(out, tmp, ms, sizes, freeze=False, delay=150, native=False):
    capture = sys.argv[2:] == ['--series'] or freeze == 'edge'
    path = tmp/'source.raw'
    trace = tmp/'events.json'
    data = random.Random(127).randbytes(sum(sizes)*4)
    path.write_bytes(data)
    for old in tmp.glob('events.json.*'):
        old.unlink()
    env = dict(os.environ, CLIENT_CAPTURE=str(int(capture)), CLIENT_NATIVE=str(int(native)), CLIENT_PCM=str(path), CLIENT_TRACE=str(trace), CLIENT_MS=str(ms),
               CLIENT_FREEZE_MS=str(delay), CLIENT_SIZES=','.join(map(str, sizes)), CLIENT_FREEZE=freeze or "none")
    if freeze == 'edge':
        # 后继只有一帧且尚未封口，桌面队列合并短写，转换器只收到完整首段。
        env['CLIENT_STALL_FRAMES'] = str(sizes[0])
    sdk = Path(env['FLUTTER_ROOT'])/'bin/cache'
    command = [sdk/'dart-sdk/bin/dart', sdk/'flutter_tools.snapshot', 'test', '--no-pub',
               '-r', 'expanded', f'--dart-define=CLIENT_DIR={out}', 'tool/client_pulse_test.dart']
    route = str(freeze).startswith('route')
    if route:
        subprocess.run(['pactl','set-default-sink','converted'],check=True)
    with recording(tmp, 'sequence', sink='replacement' if route else 'converted', rate=44100):
        proc = subprocess.run(command, cwd=ROOT/'example', env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=45)
        if proc.returncode:
            raise RuntimeError(proc.stdout[-2400:])
    events = json.loads(trace.read_text())
    raw = (tmp/'sequence.s16le').read_bytes()
    if len(raw) % 4:
        raise ValueError('Partial frame')
    start = next(i for i in range(0, len(raw), 4) if any(raw[i:i+4]))
    end = next(i+4 for i in range(len(raw)-4, -1, -4) if any(raw[i:i+4]))
    actual = raw[start:end]
    expected = reference(out, data[:sizes[0]*4] if freeze else data)
    result = dict(native=native,disableShm=os.environ.get('SA_SEQUENCE_DISABLE_SHM') == '1',
                  ms=ms, delay=delay, sizes=sizes, freeze=freeze, events=events,
                  captured=len(actual)//4, expected=len(expected)//4, trailing=(len(raw)-end)//4)
    rates = [e['rate'] for e in events if 'rate' in e]
    if route:
        expected = data[:4096] if native else reference(out, data[:4096])
        result['expected'] = len(expected)//4
        outcomes = [e for e in events if 'outcome' in e]
        retry = freeze == 'routeReopen'
        survivors = len(sizes) - (2 if retry else 1)
        result['isolated'] = (outcomes == [{'outcome':'failed','code':'routeChanged'}]*survivors
                              and sum('warmup' in e for e in events) == int(retry and not native))
    elif freeze == 'twice':
        # 各代游标相对该代起点。每次只允许在回报的目标帧处有纯静音。
        cursors = [e for e in events if 'source' in e]
        gaps = []
        joined = actual
        source = target = 0
        valid = len(cursors) == 2
        for cursor in cursors:
            source += cursor['source']
            target += cursor['target']
            valid &= 0 < source < sizes[0] and target*160//147 == source
            pos = target*4
            end_gap = pos
            while end_gap < len(joined) and not any(joined[end_gap:end_gap+4]):
                end_gap += 4
            gaps.append([target, (end_gap-pos)//4])
            joined = joined[:pos] + joined[end_gap:]
        result.update(silences=gaps, joinedExact=joined == expected, pauseOnly=valid,
                      joinedDiff=next((i//4 for i,(a,b) in enumerate(zip(joined,expected)) if a!=b),None))
    elif freeze:
        cursor, = [e for e in events if 'source' in e]
        a, b = cursor['source']*4, cursor['target']*4
        if freeze == 'edge':
            stops = [e['stalledAt'] for e in events if 'stalledAt' in e]
            if len(stops) != 1:
                raise ValueError(f'Expected one stall: {events}')
            stalled, = stops
            result['cursorMatchesStall'] = b//4 == stalled and 0 < a < sizes[0]*4
        elif not 0 < a < sizes[0]*4:
            raise ValueError(cursor)
        restored = reference(out, data[a:sizes[0]*4])
        if freeze == 'head':
            expected = expected[:b] + reference(out, data[sizes[0]*4:])
            result['expected'] = len(expected)//4
            restored = expected[b:]
        gap = len(actual) - len(expected)
        result.update(gapFrames=gap//4, pauseOnly=gap>=0 and not any(actual[b:b+gap]),
                      joinedExact=gap>=0 and actual[:b]+actual[b+gap:]==expected,
                      prefix=actual[:b] == expected[:b], freshSuffix=actual.endswith(restored),
                      continuousSuffix=actual.endswith(expected[b:]),
                      gapToFresh=(len(actual)-b-len(restored))//4)
        zeros = []
        location = 0
        for silent, run in itertools.groupby(range(0, len(actual), 4), lambda i: not any(actual[i:i+4])):
            size = sum(1 for _ in run)
            if silent:
                zeros.append([location, size])
            location += size
        result['silences'] = zeros
        if zeros:
            pos, count = zeros[0]
            result['firstAfterGap'] = next((i//4 for i,(a,b) in enumerate(
                zip(actual[(pos+count)*4:], expected[b:])) if a != b), None)
            check = min(256, len(expected)-b)
            result['suffixAtEnd'] = actual[-check:] == expected[-check:] if check else None
    if capture:
        before, after = [file.read_bytes() for file in sorted(tmp.glob('events.json.*'))]
        if freeze == 'edge' and len(before) != stalled*4:
            raise ValueError('Unexpected first-generation submission after stall')
        result.update(submittedExact=before[:b]+after == expected, resumedFrames=len(after)//4,
                      monitorEndsWithSubmitted=actual.endswith(after))
    result['exact'] = actual == expected
    result['firstDiff'] = next((i//4 for i,(a,b) in enumerate(zip(actual, expected)) if a != b), None)
    if route:
        matches = result['exact'] and result['isolated']
    else:
        matches = result['exact'] if not freeze else result['joinedExact'] and result['pauseOnly']
    opens = 4 if freeze == 'routeReopen' else 3 if freeze == 'twice' or route else 2 if freeze else 1
    passed = matches and rates == [44100]*opens and result['trailing'] >= 8820
    if capture:
        passed &= result['submittedExact'] and result.get('cursorMatchesStall', True)
    if not passed:
        folder = save_failure(out, data, raw, expected, result)
        result['artifacts'] = folder.name
        if capture:
            (folder/'before.s16le').write_bytes(before)
            (folder/'after.s16le').write_bytes(after)
    print(json.dumps(result), flush=True)
    return passed


def failure_record(tmp, case, server, error):
    # 服务进程可能先于播放器退出。临时目录销毁前保留对应组和两端日志。
    logs = {name: path.read_text(errors='replace')[-1600:]
            for name in ('server.log', 'sequence.log') if (path := tmp/name).exists()}
    return dict(case=case, serverExit=server.poll(), error=str(error)[-2400:], logs=logs)


def main(out):
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp),tmp,no_rewinds=True,fixed_rates=True,
            disable_shm=os.environ.get('SA_SEQUENCE_DISABLE_SHM') == '1') as server:
        subprocess.run(['pactl','load-module','module-null-sink','sink_name=converted',
                        'format=s16le','rate=44100','channels=2','norewinds=true'],
                       check=True,stdout=subprocess.DEVNULL)
        subprocess.run(['pactl','set-default-sink','converted'],check=True)
        os.environ['PULSE_SINK']='converted'
        cases = [(40,[1,1],False), (40,[1151,2305],False), (120,[1151,2305,20544],False),
                 (500,[48000,4800],'tail'),(500,[48000,4800],'head')]
        if sys.argv[2:] == ['--freeze-edge']:
            cases = [(120,[4800,1],'edge',0)]
        if sys.argv[2:] == ['--series']:
            cases = [(500,[48000,4800],'tail',150)]*12
        if sys.argv[2:] == ['--freeze']:
            cases = [(ms,[48000,4800],'tail') for ms in (120,500,1000)]
        if sys.argv[2:] == ['--timing']:
            cases = [(500,[48000,4800],'tail',delay) for delay in (25,70,230,465,755,920)]
        if sys.argv[2:] == ['--twice']:
            cases = [(ms,[48000,4800,2400],'twice',delay) for ms,delay in [(120,100),(500,150),(1000,260)]]
        if sys.argv[2:] in (['--route'], ['--route-native']):
            subprocess.run(['pactl','load-module','module-null-sink','sink_name=replacement',
                            'format=s16le','rate=44100','channels=2','norewinds=true'],
                           check=True,stdout=subprocess.DEVNULL)
            cases = [(500,[48000,4800],'routeTail'),(500,[48000,4800],'routeHead'),
                     (500,[48000,4800,2400],'routeTriple'), (500,[48000,4800,2400],'routeReopen')]
        results = []
        for case in cases:
            try:
                results.append(trial(out, Path(tmp), *case, native=sys.argv[2:] == ['--route-native']))
            except (RuntimeError, TimeoutError, subprocess.SubprocessError) as error:
                print(json.dumps(failure_record(Path(tmp), case, server, error)), flush=True)
                raise
        return int(not all(results))


if __name__ == '__main__':
    sys.exit(main(Path(sys.argv[1]).resolve()))
