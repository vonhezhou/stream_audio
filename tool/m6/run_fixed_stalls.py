"""Run mixed-decoder Release controls and fixed stalls. Keep the original exit codes for all trials."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

from sequence_timing import correlate, read_trace


SCENARIOS = {
    None: (('boundary', 'full'), (320, 430, 650)),
    '--handoff': (('lead', 'adts', 'paired'), (320,)),
    '--control': (('control-1', 'control-2', 'control-3'), (0,)),
    '--stagger': (('control-1', 'control-2', 'control-3'), (0,)),
    '--single': (('control-1',), (0,)),
    '--process-pause': (('pause',), (0,)),
    '--brief-pause': (('brief',), (0,)),
}


def launch_overlap(root):
    """Replay three fine-timing traces, including the actual common playback window."""
    launches = json.loads((root/'launches.json').read_text())
    if len(launches) != 3 or len({r['pid'] for r in launches}) != 3:
        raise ValueError('Expected three distinct processes')
    spans = []
    launch_to_playing = []
    for index, launch in enumerate(launches, 1):
        events, lines = read_trace(root/f'control-{index}-0')
        report = correlate(events, lines)
        if events[0]['pid'] != launch['pid'] or 'contentSpanUs' not in report.get('node', {}):
            raise ValueError('Missing or mismatched node timeline')
        spans.append(report['node']['contentSpanUs'])
        # 墙钟只同墙钟相减，节点 hostTime 仅用于三路共同内容区间。
        playing, = [int(line.split()[3]) for line in lines
                    if line.startswith('PCM_TIMING playing 0 ')]
        if playing < launch['launchUs']:
            raise ValueError('Playing before process launch')
        launch_to_playing.append(playing - launch['launchUs'])
    overlap = min(end for _, end in spans) - max(begin for begin, _ in spans)
    if overlap <= 0:
        raise ValueError('No shared playback window')
    return dict(launchToPlayingUs=launch_to_playing,
                launchOffsetsUs=[r['launchUs']-launches[0]['launchUs'] for r in launches],
                contentOffsetsUs=[begin-spans[0][0] for begin, _ in spans], overlapUs=overlap)


def attach_activity(directory, pid, lines, report):
    from process_activity import activity

    # 外部计数无效时仍保留独立的节点验收结果，整组继续报告失败。
    try:
        if 'fineDelays' not in report or not report.get('node'):
            raise ValueError('Activity requires fine timers and full node capture')
        report['activity'] = activity(directory, pid, lines, report['fineDelays'])
    except (OSError, ValueError) as error:
        report['activityError'] = str(error)


def pause_at_frame(directory, frame):
    # 仅针对同批 48 kHz、512 帧周期的 33 段诊断夹具，预留约半个周期。
    from statistics import median
    from render_phase import render_offsets

    time.sleep(4)
    lines = (directory/'stderr.log').read_text().splitlines(keepends=True)
    offsets = [t for _, t in render_offsets(l for l in lines if l.endswith('\n'))]
    if len(offsets) < 100:
        raise ValueError('Insufficient render clock history')
    expected = round((median(offsets) + frame // 512 * 32000) / 3)
    delay = expected - 6000 - time.time_ns() // 1000
    if delay <= 0:
        raise ValueError('Target frame already reached')
    # 一次长休眠实测晚醒约 10 ms。最后 20 ms 重新计算余量，不忙等。
    if delay > 20000:
        time.sleep((delay - 20000) / 1000000)
    remaining = expected - 6000 - time.time_ns() // 1000
    if remaining > 0:
        time.sleep(remaining / 1000000)
    return dict(targetFrame=frame, predictedUs=expected, remainingUs=remaining)


def brief_pause_span(directory, pid, lines, begin, end):
    # 14 ms 停顿不一定触发 20 ms 队列告警，单独检查信号窗口内的进程计数。
    from process_activity import plateaus, sample_file

    start, = [int(l.split()[3]) for l in lines if l.startswith('PCM_TIMING playing 0 ')]
    last = max(int(l.split()[4]) for l in lines if l.startswith('PCM_RENDER '))
    if not start <= begin < end <= last or end - begin < 14000:
        raise ValueError('Brief pause must occur during playback')
    with sample_file(directory) as rows:
        window = plateaus(rows, pid, begin, end)
    span = window['longest'].get('userUnchanged')
    if not span or span[0] > begin + 2000 or span[1] < end - 2000:
        raise ValueError('Insufficient user counter coverage during pause')
    return span


def run(root, scenario=None):
    app = Path(__file__).resolve().parents[2] / 'example/build/macos/Build/Products/Release/stream_audio_example.app/Contents/MacOS/stream_audio_example'
    root.mkdir(parents=True, exist_ok=False)
    brief = scenario == '--brief-pause'
    if brief and os.environ.get('SEQUENCE_ACTIVITY') != '1':
        raise ValueError('Brief pause requires process activity sampling')
    target = os.environ.get('SEQUENCE_PAUSE_FRAME')
    if target and (not brief or target not in ('278016', '280064')):
        raise ValueError('Expected a brief pause at an archived block interior')
    observer = None
    if os.environ.get('SEQUENCE_ACTIVITY') == '1':
        observer = root/'activity'
        subprocess.run(['xcrun', 'clang', '-Wall', '-Werror',
                        Path(__file__).with_name('macos_activity.c'), '-o', observer], check=True)
        # 新编译的采样程序首次启动可能晚于起播，先单独检查它的时钟。
        subprocess.run([observer], check=True)
    failed = False
    triggers, delays = SCENARIOS[scenario]
    for ms in delays:
        children = {}
        launches = []
        for trigger in triggers:
            if scenario == '--stagger' and children:
                time.sleep(2)
            directory = root / f'{trigger}-{ms}'
            directory.mkdir()
            env = dict(os.environ, SEQUENCE_MODE='decoded', SEQUENCE_STALL_MS=str(ms))
            if ms:
                env['SEQUENCE_TRIGGER'] = trigger
            else:
                env.pop('SEQUENCE_TRIGGER', None)
            with (directory/'playback.jsonl').open('w') as out, (directory/'stderr.log').open('w') as err:
                launch = time.time_ns()//1000
                children[directory] = subprocess.Popen([app], stdout=out, stderr=err, env=env)
                launches.append(dict(pid=children[directory].pid, launchUs=launch))
        monitors = {}
        if observer:
            for directory, child in children.items():
                with (directory/'activity.log').open('w') as out:
                    monitors[directory] = subprocess.Popen([observer, str(child.pid)], stdout=out)
        if scenario in ('--control', '--stagger'):
            (root/'launches.json').write_text(json.dumps(launches, indent=2)+'\n')
        if scenario == '--process-pause' or brief:
            # 只针对本次创建的一个子进程，作为全进程停顿的阳性对照。
            directory, child = next(iter(children.items()))
            timing = {}
            if target:
                timing = pause_at_frame(directory, int(target))
            else:
                time.sleep(6)
            if child.poll() is not None:
                raise RuntimeError('Probe exited before pause')
            begin = time.time_ns()//1000
            try:
                child.send_signal(signal.SIGSTOP)
                time.sleep(0.014 if brief else 0.050)
            finally:
                child.send_signal(signal.SIGCONT)
            end = time.time_ns()//1000
            (directory/'pause.json').write_text(json.dumps(dict(pid=child.pid, beginUs=begin, endUs=end, **timing))+'\n')
        for directory, child in children.items():
            status = child.wait()
            (directory/'exit-code').write_text(f'{status}\n')
        for directory, child in children.items():
            monitor_failed = observer and monitors[directory].wait()
            try:
                events, lines = read_trace(directory)
                report = correlate(events, lines)
                if os.environ.get('SEQUENCE_OVERLOAD') == '1' and 'overloadHostUs' not in report:
                    raise ValueError('Missing overload observation')
                if brief or scenario == '--process-pause':
                    if not report.get('node') or 'fineDelays' not in report:
                        raise ValueError('Expected full capture and fine timer settings')
                if scenario == '--process-pause':
                    for source, spans in report['fineDelays'].items():
                        if not any(a <= begin + 2000 and b >= end - 2000 for a, b in spans):
                            raise ValueError(f'Missing {source} timer interval across pause')
                preparation = os.environ.get('SEQUENCE_PREPARATION')
                if preparation is not None:
                    start = events[0]
                    if (start.get('preparation') != preparation or not start.get('fineTiming')
                            or (preparation in ('format', 'query')) != (start.get('outputRate', 0) > 0)
                            or (preparation in ('format', 'wait') and start['elapsedUs'] < 10_000_000)):
                        raise ValueError('Missing output preparation or wait interval')
                requested = os.environ.get('SEQUENCE_TAP')
                if requested is not None and report.get('tap', {}).get('mode') != requested:
                    raise ValueError('Requested tap mode absent from trace')
            except ValueError as error:
                # 单路日志不完整时仍分析其他进程，保留失败状态。
                failed = True
                print(directory.name, 'invalid trace:', error, file=sys.stderr)
                continue
            if observer:
                if monitor_failed or events[0]['pid'] != child.pid:
                    report['activityError'] = 'Activity sampler failed or process changed'
                else:
                    attach_activity(directory, child.pid, lines, report)
                    if brief and 'activity' in report:
                        try:
                            report['pauseUserSpanUs'] = brief_pause_span(
                                directory, child.pid, lines, begin, end)
                        except (OSError, ValueError) as error:
                            report['activityError'] = str(error)
                if 'activityError' in report:
                    failed = True
                    print(directory.name, 'invalid trace:', report['activityError'], file=sys.stderr)
                else:
                    print(directory.name, report['activity'], flush=True)
            (directory/'timing.json').write_text(json.dumps(report, indent=2)+'\n')
            buffers = [trial.get('oggLead', trial)['bufferedUs'] for trial in report.get('trials', [])]
            print(directory.name, 'exit', child.returncode, 'gaps', report['gaps'],
                  'bufferedUs', buffers, 'node', report.get('node'), flush=True)
            failed |= bool(child.returncode or report['gaps'] or report['playbackFailed'])
            failed |= not report.get('node', {}).get('continuous', True)
    if scenario == '--stagger':
        print('stagger', launch_overlap(root))
    return int(failed)


if __name__ == '__main__':
    if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] not in SCENARIOS):
        sys.exit('usage: run_fixed_stalls.py OUTPUT [--handoff|--control|--stagger|--single|--process-pause|--brief-pause]')
    sys.exit(run(Path(sys.argv[1]), *sys.argv[2:]))
