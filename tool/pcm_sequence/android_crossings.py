"""Compare API 33 shifts with bounded guest cursor intervals around each boundary."""
import argparse
from collections import Counter
import json
from pathlib import Path

from android_alsa import bracket, parse, span
from android_packet_position import direct_rows
from android_packets import PERIOD, packet_index
from virtio_template import read


def classify(samples, block, delta):
    # 以源帧号为共同坐标，不直接相减宿主与来宾时间戳。
    if block % PERIOD or delta < 0:
        raise ValueError('Invalid period or shift')
    windows = [span(samples, block+i*PERIOD, block+(i+1)*PERIOD) for i in (-1, 0, 1)]
    nominal = PERIOD*1000
    result = {}
    for name, (low, high) in zip(('before', 'after', 'next'), windows):
        if low*48 > nominal:
            result[name+'Long'] = 1
        elif high*48 < nominal:
            result[name+'Short'] = 1
        else:
            result[name+'Uncertain'] = 1
    if windows[1][0]*48 > nominal and windows[2][1]*48 < nominal:
        result['longThenShort'] = 1
    if delta and all(high*48 < nominal+delta*1000 for _, high in windows):
        result['allBelowShift'] = 1
    return result


def alignment(samples, start, end, extra):
    # hw_ptr 只落在周期边界。偏移 ((k-1)P, kP] 对应同一对跨越区间。
    if (start % PERIOD or end % PERIOD or start >= end or extra < 0
            or any(s[3] % PERIOD for s in samples)):
        raise ValueError('Invalid alignment grid')
    first = (samples[0][3]-start)//PERIOD+1
    last = (samples[-1][3]-end)//PERIOD
    if first > last:
        raise ValueError('No complete alignment')
    upper = {k: span(samples, start+k*PERIOD, end+k*PERIOD)[1]
             for k in range(first, last+1)}
    possible = [k for k, us in upper.items() if us*48 >= (end-start+extra)*1000]
    return dict(firstK=first, lastK=last, maxUs=max(upper.values()),
                possibleK=possible)


def variation(points, times):
    # 回采帧号与来宾时刻之差的区间，单位为千分之一帧。只比较同一遍内部。
    lower = max(frame*1000-times[block][1]*48 for block, frame in points)
    upper = min(frame*1000-times[block][0]*48 for block, frame in points)
    return max(0, lower-upper)


def drift(samples, rows):
    # 每遍的首端在第一个交界之前一个周期。只用相对帧数，舍去遍间静音。
    copies = []
    for block, _, _, delta in rows:
        if not copies or block != copies[-1][-1][0]+PERIOD:
            copies.append([(block-PERIOD, 0)])
        copies[-1].append((block, copies[-1][-1][1]+PERIOD+delta))
    if [len(c) for c in copies] != [22, 22]:
        raise ValueError('Expected two complete 21-period windows')
    first = (samples[0][3]-copies[0][0][0])//PERIOD+1
    last = (samples[-1][3]-copies[-1][-1][0])//PERIOD
    heads = {b: bracket(samples, b)
             for b in range(samples[0][3]+PERIOD, samples[-1][3]+1, PERIOD)}
    observed, control, difference = [], [], []
    for k in range(first, last+1):
        times = {b: heads[b+k*PERIOD] for copy in copies for b, _ in copy}
        actual = max(variation(copy, times) for copy in copies)
        nominal = max(variation([(b, b) for b, _ in copy], times) for copy in copies)
        observed.append(actual)
        control.append(nominal)
        difference.append(actual-nominal)
    return dict(minFrames=min(observed)/1000, controlFrames=min(control)/1000,
                pairedMinDifference=min(difference)/1000,
                pairedMaxDifference=max(difference)/1000)


def common_offsets(windows):
    # 只检验有增帧的窗口。零增帧对照与没有共同解分别用 null 和 [] 表示。
    candidates = [set(w['alignment']['possibleK']) for w in windows if w['extra']]
    return sorted(set.intersection(*candidates)) if candidates else None


def check_periods(samples, rows, offsets):
    if offsets is None:
        return None
    # 在同一偏移下逐个检验发生位移的周期，保留首个不满足上界的交界。
    rejected, remaining = [], []
    for k in offsets:
        for block, _, _, delta in rows:
            if not delta:
                continue
            end = block+k*PERIOD
            high = span(samples, end-PERIOD, end)[1]
            if high*48 < (PERIOD+delta)*1000:
                rejected.append(dict(k=k, block=block, delta=delta, upperUs=high))
                break
        else:
            remaining.append(k)
    return dict(remaining=remaining, rejected=rejected)


def clusters(samples, rows):
    # 只合并源帧号连续的正位移。使用整窗首尾的采样区间，避免重复计算内部采样误差。
    groups = []
    for block, _, _, delta in rows:
        if not delta:
            continue
        if not groups or groups[-1][-1][0]+PERIOD != block:
            groups.append([])
        groups[-1].append((block, delta))
    for group in groups:
        if len(group) < 2:
            continue
        start = group[0][0]-PERIOD
        end = group[-1][0]
        extra = sum(delta for _, delta in group)
        ranges = [span(samples, start+d, end+d) for d in (-PERIOD, 0, PERIOD)]
        yield dict(first=start+PERIOD, last=end, extra=extra, elapsedUs=ranges,
                   alignment=alignment(samples, start, end, extra),
                   below=all(high*48 < (end-start+extra)*1000 for _, high in ranges))


def analyze(root):
    results = {}
    for mode in ('t100', 't200', 't50', 't100b', 'alsa-silent', 'alsa-wav', 'alsa-trace'):
        folder = root/('android-alsa' if mode.startswith('alsa') else 'android-timer')
        first = 2 if mode == 't100' else 1
        counts = {key: Counter() for key in ('shift', 'steady')}
        unresolved, runs, copies, shared, checks = [], [], [], {}, {}
        variations = {}
        for index in range(first, first+4):
            path = folder/f'{mode}-{index}.json'
            report, raw = read(root, path)
            packet_index(path.with_suffix('.txt').read_text().splitlines(), len(raw))
            _, samples = parse(path.with_suffix('.status'))
            if 'unresolved' in report:
                unresolved.append(path.stem)
                continue
            if report['period'] != PERIOD:
                raise ValueError('Unexpected period')
            rows = direct_rows(report)
            windows = list(clusters(samples, rows))
            runs.extend(dict(name=path.stem, **w) for w in windows)
            for first_block in (5, 32):
                start = first_block*PERIOD
                end = start+21*PERIOD
                extra = sum(d for b, _, _, d in rows if start < b <= end)
                window = dict(name=path.stem, start=start, extra=extra,
                              alignment=alignment(samples, start, end, extra))
                windows.append(window)
                copies.append(window)
            shared[path.stem] = common_offsets(windows)
            checks[path.stem] = check_periods(samples, rows, shared[path.stem])
            variations[path.stem] = drift(samples, rows)
            for block, _, _, delta in rows:
                bucket = counts['shift' if delta else 'steady']
                bucket['total'] += 1
                bucket.update(classify(samples, block, delta))
        results[mode] = dict(unresolved=unresolved, clusters=runs, copies=copies,
                             sharedK=shared, periods=checks, drift=variations, **counts)
    return results


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    print(json.dumps(analyze(parser.parse_args().root), indent=2))
