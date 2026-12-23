#!/usr/bin/env python3
"""Build/test the exact vendored decoder with ASan+UBSan (host C compiler)."""
import hashlib
import json
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[2]
work = root / 'build/validation/m7'
work.mkdir(parents=True, exist_ok=True)
base = root / 'packages/stream_audio_android/android/src/main/cpp'
manifest = json.loads((base / 'vendor-manifest.json').read_text())
includes = ['include', 'vendor/include', 'vendor', 'vendor/celt', 'vendor/silk',
            'vendor/silk/float', 'vendor/dnn', 'ogg_vendor/libogg-1.3.6/include',
            'ogg_vendor/opusfile-0.12/include']
source_files = [base / 'vendor' / p for p in manifest['files'] if p.endswith('.c')]
source_files += list((base / 'ogg_vendor').rglob('*.c'))
command = ['cc', '-g', '-O1', '-pthread', '-fsanitize=address,undefined', '-fno-omit-frame-pointer',
           '-DOPUS_BUILD', '-DVAR_ARRAYS', '-DDISABLE_DEBUG_FLOAT', '-DENABLE_HARDENING']
command += [f'-I{base / p}' for p in includes]
command += [str(p) for p in source_files]
command += [str(base / 'stream_audio_ogg.c'), str(root / 'tool/m7/native/ogg_stream_check.c'),
            '-o', str(work / 'ogg-stream-check')]
subprocess.run(command, check=True)
subprocess.run(['cc', f'-I{base / includes[-2]}', str(root / 'tool/m7/ogg_repack.c'),
                str(base / 'ogg_vendor/libogg-1.3.6/src/framing.c'), '-o', str(work / 'ogg-repack')], check=True)
rows = []
fixtures = []
for name in ['mono', 'stereo']:
    source = root / f'example/assets/audio/opus_{name}.ogg'
    data = source.read_bytes()
    fixtures.append({'name': name, 'sha256': hashlib.sha256(data).hexdigest()})
    corrupt = bytearray(data)
    corrupt[-1] ^= 1
    cases = [('complete', data, -1), ('truncated', data[:-1], -1),
             ('crc', corrupt, -1), ('tailJunk', data + bytes(128), -1), ('chained', data + data, -2), ('empty', b'', -1)]
    reference = None
    for variant, contents, expected in cases:
        path = work / f'ogg-core-{name}-{variant}.ogg'
        path.write_bytes(contents)
        for chunk in (1, 17, 511, 8192):
            result = json.loads(subprocess.check_output([str(work / 'ogg-stream-check'), str(path), str(chunk)], text=True))
            assert result['status'] == expected, (variant, result)
            if variant in ('complete', 'tailJunk'):
                assert result['frames'] == 14400
                signature = (result['frames'], result['channels'], result['hash'])
                if reference is None: reference = signature
                assert signature == reference
            rows.append(dict(name=name, variant=variant, chunk=chunk, **result))
    for limit in (0, 960, 4800, 5760, 5761):
        result = json.loads(subprocess.check_output(
            [str(work / 'ogg-stream-check'), str(source), '8192', str(limit)], text=True))
        assert result['status'] == -1
        assert (result['frames'], result['channels'], result['hash']) == reference
        if not limit:
            single = result
        assert result['first'] == single['first']
        if limit in (4800, 5760):
            assert result['blocks'] < single['blocks'] and result['peak'] <= limit
        else:
            assert result == single
        rows.append(dict(name=name, variant='batch', limit=limit, chunk=8192, **result))
source = root / 'example/assets/audio/opus_mono.ogg'
for mode, expected in [('tags200000', -1), ('tags300000', -4), ('largeAudio', -4)]:
    path = work / f'ogg-core-{mode}.ogg'
    subprocess.run([str(work / 'ogg-repack'), str(source), str(path), mode], check=True)
    for chunk in (511, 8192):
        result = json.loads(subprocess.check_output([str(work / 'ogg-stream-check'), str(path), str(chunk)], text=True))
        assert result['status'] == expected, (mode, result)
        if expected == -1: assert result['frames'] == 14400
        rows.append(dict(name='mono', variant=mode, chunk=chunk, **result))
for name in ['mono', 'stereo']:
    source = root / f'example/assets/audio/opus_{name}.ogg'
    for mode in ['noEos', 'mapping1']:
        path = work / f'ogg-core-{name}-{mode}.ogg'
        subprocess.run([str(work / 'ogg-repack'), str(source), str(path), mode], check=True)
        reference = None
        for chunk in (1, 17, 511, 8192):
            result = json.loads(subprocess.check_output([str(work / 'ogg-stream-check'), str(path), str(chunk)], text=True))
            assert result['status'] == -1, (mode, result)
            signature = (result['frames'], result['channels'], result['hash'])
            if reference is None: reference = signature
            assert signature == reference
            if mode == 'mapping1':
                original = next(r for r in rows if r['name'] == name and r['variant'] == 'complete')
                assert signature == (original['frames'], original['channels'], original['hash'])
            rows.append(dict(name=name, variant=mode, chunk=chunk, **result))
print(json.dumps({'libraries' : ['libogg 1.3.6', 'opusfile 0.12', 'portable libopus 1.6.1'],
    'sanitizers': ['address', 'undefined'], 'cancelCyclesPerCase': 30,
    'fixtures': fixtures, 'cases': rows}, indent=2))
