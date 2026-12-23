"""Build the independent Release soak entry or just its native simulator fixtures with silent 48 kHz mono files."""
import argparse
import base64
import json
import os
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--platform', choices=['macos', 'android', 'fixtures'], default='macos')
length = parser.add_mutually_exclusive_group()
length.add_argument('--requests', type=int, default=9600)
length.add_argument('--duration-ms', type=int, help='Equal total content duration for each short segment size')
parser.add_argument('--timing', action='store_true', help='Instrument macOS PCM handoff for short diagnostic runs')
parser.add_argument('--blocks', action='store_true', help='Trace decoded PCM blocks for fixed macOS timing trials')
parser.add_argument('--opening', action='store_true', help='Trace short decoder creation and subscription')
parser.add_argument('--fine-timing', action='store_true', help='Observe 20 ms timer intervals in mixed node runs')
parser.add_argument('--node-clock', action='store_true', help='Tag silent frames and inspect muted player tap')
parser.add_argument('--render', action='store_true', help='Trace macOS dataRendered callbacks')
parser.add_argument('--delivery', action='store_true', help='Trace macOS snapshot delivery')
parser.add_argument('--short', action='store_true', help='Build macOS short PCM/Ogg boundary probe')
parser.add_argument('--handoff', action='store_true', help='Trace mixed decoded writes and decoder acknowledgements')
parser.add_argument('--main-cpu', action='store_true', help='Measure CPU time between delayed main queue ticks')
args = parser.parse_args()
if args.handoff and (args.short or not args.delivery or not args.blocks):
    parser.error('--handoff requires mixed --timing --blocks --delivery')
if args.main_cpu and not args.timing:
    parser.error('--main-cpu requires --timing')
if args.opening and not (args.short and args.blocks):
    parser.error('--opening requires --short --blocks --timing')
if args.fine_timing and (not args.node_clock or args.short):
    parser.error('--fine-timing requires the mixed --node-clock build')
if args.node_clock and not args.render:
    parser.error('--node-clock requires --render --timing')
if args.render and not (args.timing and (args.short or args.blocks)):
    parser.error('--render requires --timing and either --short or --blocks')
if args.node_clock and (args.duration_ms or args.requests * (96 if args.short else 384)) > 3600000:
    parser.error('Frame tags cover at most one hour of content')
if args.delivery and not (args.timing and (args.short or args.blocks)):
    parser.error('--delivery requires --timing and either --short or --blocks')
if args.blocks and not args.timing:
    parser.error('--blocks requires --timing')
if args.short and args.platform != 'macos':
    parser.error('Short probe requires a macOS build')
if args.timing and args.platform != 'macos':
    parser.error('Timing instrumentation requires macOS')
if args.duration_ms is not None and (not args.short or args.duration_ms < 288 or args.duration_ms % 96):
    parser.error('--duration-ms requires --short and at least three whole 96 ms segments')
if args.requests < 3 or args.requests % 3:
    parser.error('Expected complete MP3/ADTS/Ogg cycles')

defines = {}
files = [
    ('MP3', 'libmp3lame', 'mp3', ['-frames:a', '16', '-write_xing', '0', '-id3v2_version', '0'], 384),
    ('ADTS', 'aac', 'adts', ['-frames:a', '18'], 384),
    ('OGG', 'libopus', 'ogg', ['-t', '0.384'], 384),
]
if args.short:
    files = [('OGG_' + str(ms), 'libopus', 'ogg', ['-t', str(ms / 1000)], ms)
             for ms in (12, 24, 48, 96)]
for name, codec, fmt, limit, ms in files:
    audio = subprocess.check_output([
        'ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=mono',
        '-c:a', codec, '-b:a', '64k', *limit, '-f', fmt, 'pipe:1'
    ])
    # 编码器 flush 可追加帧，按完整包裁至目标帧数，保留 Ogg 自身的尾部裁剪。
    if fmt != 'ogg':
        audio = subprocess.check_output([
            'ffmpeg', '-v', 'error', '-i', 'pipe:0', '-c:a', 'copy', *limit, '-f', fmt, 'pipe:1'
        ], input=audio)
    pcm = subprocess.check_output([
        'ffmpeg', '-v', 'error', '-i', 'pipe:0', '-f', 's16le', 'pipe:1'
    ], input=audio)
    if pcm != bytes(ms * 48 * 2):
        raise ValueError(f'{name}: expected exactly {ms * 48} silent frames, got {len(pcm)//2}')
    defines['SILENT_' + name] = base64.b64encode(audio).decode()
if args.short:
    defines = {'SHORT_OGG': json.dumps(defines)}
    if args.duration_ms is not None:
        defines['SHORT_DURATION_MS'] = str(args.duration_ms)
path = root / 'build/validation/m6' / ('short-fixtures.json' if args.short else 'sequence-fixtures.json')
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(defines))
if args.platform == 'fixtures':
    print(path)
    raise SystemExit(0)
target = ['macos', '--no-pub']
env = os.environ.copy()
if args.timing:
    config = path.with_name('sequence-timing.xcconfig')
    flags = '-D SEQUENCE_TIMING' + (' -D SHORT_SEQUENCE_TIMING' if args.short else '')
    if args.handoff:
        flags += ' -D SEQUENCE_HANDOFF'
        target.append('--dart-define=SEQUENCE_HANDOFF=true')
    if args.main_cpu:
        flags += ' -D SEQUENCE_MAIN_CPU'
        target.append('--dart-define=SEQUENCE_MAIN_CPU=true')
    if args.opening:
        flags += ' -D SEQUENCE_OPEN_TIMING'
        target.append('--dart-define=SEQUENCE_OPEN_TIMING=true')
    if args.fine_timing:
        flags += ' -D SEQUENCE_FINE_TIMING'
        target.append('--dart-define=SEQUENCE_FINE_TIMING=true')
    if args.node_clock:
        flags += ' -D SEQUENCE_NODE_CLOCK'
        target.append('--dart-define=SEQUENCE_NODE_CLOCK=true')
    if args.render:
        flags += ' -D SEQUENCE_RENDER_TIMING'
        target.append('--dart-define=SEQUENCE_RENDER_TIMING=true')
    if args.delivery:
        flags += ' -D SEQUENCE_DELIVERY_TIMING'
        target.append('--dart-define=SEQUENCE_DELIVERY_TIMING=true')
    if args.blocks:
        flags += ' -D SEQUENCE_BLOCK_TIMING'
        if args.short:
            target.append('--dart-define=SHORT_BLOCK_TIMING=true')
    config.write_text(f'OTHER_SWIFT_FLAGS = $(inherited) {flags}\n')
    env['XCODE_XCCONFIG_FILE'] = str(config)
    target.append('--dart-define=SEQUENCE_TIMING=true')
if args.platform == 'android':
    target = ['apk', '--target-platform', 'android-arm64']
    env['ORG_GRADLE_PROJECT_audioSoak'] = 'true'
subprocess.run(['flutter', 'build', *target, '--release',
                '--target=tool/sequence_soak.dart', f'--dart-define-from-file={path}',
                f'--dart-define=SOAK_BATCHES={args.requests}'], check=True, cwd=root / 'example', env=env)
