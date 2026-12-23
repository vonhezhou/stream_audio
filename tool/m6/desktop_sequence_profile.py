"""Profile only the local desktop sequence soak started by this command."""
import argparse
import json
import os
import sys
import tempfile
from pathlib import Path
import re
import subprocess
import urllib.parse
import urllib.request


ROOT = Path(__file__).resolve().parents[2]
CLASSES = {'ResampledOutput', 'PhaseHistory', 'PulseOutput', 'PulseSession', '_Connection', '_PcmRun', 'Worker', 'SequenceStream', 'AudioStream',
           'Decoder', 'DecodeWindow', 'Compressed', 'Playback', 'OggDecoder', 'StreamAudioPlayer'}
CHECKPOINTS = {1200, 6000, 12000, 18000, 22800}


def profile(base, sample):
    # 只连接当前测试进程输出的本机地址，不持久化 VM 服务凭证。
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def query(method, **args):
        url = base.rstrip('/') + '/' + method + '?' + urllib.parse.urlencode(args)
        with client.open(url, timeout=5) as response:
            return json.load(response)['result']

    isolates = query('getVM')['isolates']
    if len(isolates) != 2:
        raise ValueError('Expected application and playback worker')
    for isolate in isolates:
        data = query('getAllocationProfile', isolateId=isolate['id'], gc='true')
        live = {name: 0 for name in CLASSES}
        for member in data['members']:
            name = member['class']['name']
            if name in live:
                live[name] += member['instancesCurrent']
        if not live['Playback'] or not live['SequenceStream']:
            raise ValueError('Missing active sequence or worker')
        yield dict(sample, isolate=isolate['name'], memory=data['memoryUsage'],
                   instancesCurrent=dict(sorted(live.items())))


def zone_summary(pid):
    # 只保留本次测试进程的内存区域统计，丢弃路径和地址。
    text = subprocess.check_output(['vmmap', '-summary', '-pages', str(pid)],
                                   text=True, timeout=10)
    regions, separator, zones = text.partition('\nMALLOC ZONE ')
    if not separator or 'PAGES' not in regions:
        raise ValueError('Missing vmmap page summary')
    result = {}
    for line in regions.splitlines():
        fields = line.split()
        if len(fields) == 9 and fields[0] in ('Untagged', 'Stack', 'TOTAL', 'VM_ALLOCATE'):
            result[fields[0]] = dict(dirtyPages=float(fields[3]), swappedPages=float(fields[4]),
                                     regions=int(fields[8]))
    for line in zones.splitlines():
        fields = line.split()
        if len(fields) == 10 and fields[0] == 'TOTAL':
            result['malloc'] = dict(dirtyPages=int(fields[3]), swappedPages=int(fields[4]),
                                    objects=int(fields[5]), allocated=fields[6])
    if not {'TOTAL', 'malloc'} <= result.keys():
        raise ValueError('Incomplete vmmap totals')
    result['pageBytes'] = os.sysconf('SC_PAGE_SIZE')
    return result


def main():
    library = ROOT/'build/validation/pcm_sequence/libdesktop_sequence.dylib'
    if not library.is_file():
        raise SystemExit('Build with sh tool/pcm_sequence/check_desktop_macos.sh first')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pulse', action='store_true', help='Use the private PulseAudio host')
    parser.add_argument('--converted', action='store_true', help='Check the 44.1 kHz conversion path')
    parser.add_argument('--observe', choices=['off', 'service', 'profile'],
                        help='Collect macOS footprint with VM off, idle or profiled')
    parser.add_argument('--pcm', action='store_true', help='Bypass independent decoders')
    parser.add_argument('--windows', type=int, default=1,
                        help='Consecutive 24000-request windows in a single process')
    parser.add_argument('--zones', action='store_true', help='Sample vmmap once per window')
    args = parser.parse_args()
    if args.zones and args.observe != 'off':
        parser.error('--zones requires --observe off')
    if args.windows < 1 or (args.windows != 1 and args.observe != 'off'):
        parser.error('Repeated windows require --observe off and a positive window count')
    if args.observe and (args.pulse or sys.platform != 'darwin'):
        parser.error('--observe requires accelerated playback on macOS')
    if args.pcm and args.observe != 'off':
        parser.error('--pcm requires --observe off')
    if args.pulse:
        sys.path.insert(0, str(ROOT / 'tool/pcm_sequence'))
        from linux_wave import host_command, private_server
        command = host_command('--enable-vmservice', '-v', '--dart-define=PULSE_SOAK=true',
                               '--dart-define=SOAK_BATCHES=600')
        with tempfile.TemporaryDirectory() as runtime, private_server(
                Path(runtime), runtime, fixed_rates=args.converted, disable_shm=args.converted,
                no_rewinds=args.converted, rate=44100 if args.converted else 48000):
            run(command, 600, {30, 150, 300, 450, 570}, converted=args.converted)
    else:
        total = 24000 * args.windows
        checkpoints = {i * 24000 + n for i in range(args.windows) for n in CHECKPOINTS}
        command = ['flutter', 'test', '--no-pub', '-v',
                   f'--dart-define=STREAM_AUDIO_DESKTOP_TEST_LIBRARY={library}',
                   f'--dart-define=SOAK_BATCHES={total}']
        if args.observe != 'off':
            command.append('--enable-vmservice')
        if args.pcm:
            command.append('--dart-define=SOAK_PCM=true')
        if args.converted:
            command.append('--dart-define=SOAK_CONVERTED=true')
        command.extend(['tool/desktop_sequence_soak_test.dart', '-r', 'expanded'])
        if args.converted or args.observe:
            # 和 Pulse 宿主一致，绕开会丢失 DYLD_LIBRARY_PATH 的启动脚本。
            sdk = Path(os.environ['FLUTTER_ROOT']) / 'bin/cache'
            command[:1] = [sdk / 'dart-sdk/bin/dart', sdk / 'flutter_tools.snapshot']
        run(command, total, checkpoints, converted=args.converted, observe=args.observe, pcm=args.pcm, zones=args.zones)


def run(command, total, checkpoints, *, converted=False, observe=None, pcm=False, zones=False):
    reports = []
    footprint = ROOT / 'build/validation/m6/macos_footprint'
    if observe and not footprint.is_file():
        raise SystemExit('Build tool/m6/macos_footprint.c first')
    seen = set()
    base = None
    complete = False
    with subprocess.Popen(command, cwd=ROOT/'example', stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) as proc:
        for line in proc.stdout:
            uri = re.search(r'VM Service uri is available at (http://127\.0\.0\.1:\d+/\S*)', line)
            if uri:
                base = uri[1]
            match = re.search(r'\{"completed":\d+,[^}]+\}', line)
            if not match:
                continue
            sample = json.loads(match[0])
            count = sample['completed']
            if count == total:
                complete = (sample['outputs'] == 1 and sample['marks'] == count
                            and sample.get('pcm', False) == pcm
                            and sample['decoders'] == (0 if pcm else count))
            if count not in checkpoints or count in seen:
                continue
            if observe:
                if bool(base) != (observe != 'off'):
                    raise SystemExit('Unexpected VM service state')
                sample['observe'] = observe
                sample['converted'] = converted
                sample['footprintBytes'] = int(subprocess.check_output([footprint, str(sample['pid'])]))
                if zones and count % 24000 == 12000:
                    sample['zones'] = zone_summary(sample['pid'])
                if observe != 'profile':
                    seen.add(count)
                    reports.append(sample)
                    print(f'Observed {count}/{total}', file=sys.stderr, flush=True)
                    continue
            if not base:
                raise SystemExit('Missing local VM service URI')
            seen.add(count)
            reports.extend(profile(base, sample))
            print(f'Profiled {count}/{total}', file=sys.stderr, flush=True)
    if proc.returncode or not complete or seen != checkpoints:
        raise SystemExit(f'Incomplete soak, exit={proc.returncode}, checkpoints={sorted(seen)}')
    for report in reports:
        if converted and observe in (None, 'profile'):
            live = report['instancesCurrent']
            if live['ResampledOutput'] != 1 or live['PhaseHistory'] != 1:
                raise SystemExit(f'Unexpected converter lifetime: {live}')
        print(json.dumps(report))


if __name__ == '__main__':
    main()
