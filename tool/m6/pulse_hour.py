"""在 macOS 私有 PulseAudio 空输出上采集播放器与服务的小时内存趋势。"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from sequence_soak_report import require, trend

ROOT = Path(__file__).resolve().parents[2]
TOTAL = 9600
STEP = 30


def summarize(rows):
    require([r['completed'] for r in rows] == list(range(STEP, TOTAL + 1, STEP)),
            'Missing or repeated checkpoint')
    require(len({(r['pid'], r['serverPid']) for r in rows}) == 1 and
            rows[0]['pid'] != rows[0]['serverPid'], 'Unexpected process identity')
    require(rows[0]['elapsedMs'] < 30000 and rows[-1]['elapsedMs'] >= 3600000 and
            all(0 < b['elapsedMs'] - a['elapsedMs'] < 60000 for a, b in zip(rows, rows[1:])),
            'Insufficient real-time coverage')
    require(all(r['outputs'] == 1 and r['completed'] <= r['marks'] <= r['decoders']
                <= min(TOTAL, r['completed'] + 1) for r in rows), 'Unexpected sequence counters')
    # 末条在测试退出时打印，进程可能已经退出，不对复用的 PID 取样。
    fields = ('rssBytes', 'footprintBytes', 'serverFootprintBytes')
    require(all(r[k] > 0 for k in fields for r in rows[:-1]), 'Invalid memory sample')
    steady = [r for r in rows[:-1] if 300000 <= r['elapsedMs'] < 3600000]
    return dict(completed=TOTAL, elapsedMs=rows[-1]['elapsedMs'],
                trendsMiB={k: trend(steady, k) for k in fields})


def capture():
    sys.path.insert(0, str(ROOT / 'tool/pcm_sequence'))
    from linux_wave import host_command, private_server
    meter = ROOT / 'build/validation/m6/macos_footprint'
    require(sys.platform == 'darwin' and meter.is_file(), 'Build macos_footprint on macOS')
    command = host_command('--dart-define=PULSE_SOAK=true', f'--dart-define=SOAK_BATCHES={TOTAL}')
    rows = []
    with tempfile.TemporaryDirectory() as runtime, private_server(
            Path(runtime), runtime, fixed_rates=True, disable_shm=True,
            no_rewinds=True, rate=44100) as server, subprocess.Popen(
                command, cwd=ROOT/'example', stdout=subprocess.PIPE, text=True) as proc:
        for line in proc.stdout:
            match = re.search(r'\{"completed":\d+,[^}]+\}', line)
            if not match:
                print(line.rstrip(), file=sys.stderr)
                continue
            row = json.loads(match[0])
            row['serverPid'] = server.pid
            if row['completed'] < TOTAL:
                row['footprintBytes'] = int(subprocess.check_output([meter, str(row['pid'])]))
                row['serverFootprintBytes'] = int(subprocess.check_output([meter, str(server.pid)]))
            print(json.dumps(row), flush=True)
            rows.append(row)
        require(proc.wait() == 0, 'Flutter soak failed')
    print(json.dumps({'summary': summarize(rows)}), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--log', type=Path)
    args = parser.parse_args()
    if args.log:
        rows = [json.loads(line) for line in args.log.read_text().splitlines()]
        require(rows and 'summary' in rows[-1], 'Missing successful test exit')
        report = summarize(rows[:-1])
        require(report == rows[-1]['summary'], 'Summary mismatch')
        print(json.dumps(report, indent=2))
    else:
        capture()
