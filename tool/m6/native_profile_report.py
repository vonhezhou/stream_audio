#!/usr/bin/env python3
"""Summarize xctrace time-profile XML; inclusive groups overlap, never sum them."""
import collections
import json
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def summarize(path):
    root = ET.parse(path).getroot()
    ids = {e.get('id'): e for e in root.iter() if e.get('id')}

    def resolve(element):
        while element is not None and element.get('ref'):
            element = ids[element.get('ref')]
        return element

    threads = collections.Counter()
    inclusive = collections.Counter()
    leaf = collections.Counter()
    groups = collections.Counter()
    total = missing = samples = 0
    for row in root.findall('.//row'):
        weight = int(resolve(row.find('weight')).text)
        total += weight
        samples += 1
        thread = resolve(row.find('thread')).get('fmt', 'unknown').split(' (')[0]
        threads[thread] += weight
        stack = resolve(row.find('tagged-backtrace'))
        if stack is None:
            missing += weight
            continue
        frames = [resolve(f) for f in stack.findall('frame')]
        names = [f.get('name', 'unknown') for f in frames]
        binaries = [resolve(f.find('binary')) for f in frames]
        libraries = {b.get('name', '') for b in binaries if b is not None}
        for name in set(names):
            inclusive[name] += weight
        if names:
            leaf[names[0]] += weight
        if any('CompressedFramer' in n for n in names):
            groups['framer'] += weight
        if any(any(c in n for c in ('CompressedFramer', 'CompressedOutput', 'PcmOutput')) for n in names):
            groups['plugin_inclusive'] += weight
        if any(any(c in n for c in ('caulk::', 'AudioConverter', 'AVAudio', 'AudioUnit')) for n in names) or libraries & {'CoreAudio', 'AudioToolboxCore', 'AudioToolbox', 'AVFAudio', 'libAudioDSP.dylib', 'caulk'}:
            groups['audio_system_inclusive'] += weight
        if 'FlutterMacOS' in libraries:
            groups['flutter_engine_inclusive'] += weight
        if 'Dart Profiler' in thread:
            groups['dart_profiler_thread'] += weight
    if not total:
        raise ValueError('No CPU samples')

    def ranked(counter, limit=None):
        return [{'name': k, 'weightMs': v / 1e6, 'percent': v / total * 100}
                for k, v in sorted(counter.items(), key=lambda item: (-item[1], item[0]))[:limit]]

    return {
        'source': Path(path).name,
        'samples': samples,
        'sampledWeightMs': total / 1e6,
        'missingStackWeightMs': missing / 1e6,
        'groupsAreInclusiveAndOverlap': True,
        'groups': ranked(groups),
        'threads': ranked(threads),
        'topInclusiveFrames': ranked(inclusive, 40),
        'topLeafFrames': ranked(leaf, 25),
        'framerFrames': ranked(collections.Counter({k: v for k, v in inclusive.items() if 'CompressedFramer' in k})),
    }


if __name__ == '__main__':
    print(json.dumps(summarize(sys.argv[1]), ensure_ascii=False, indent=2))
