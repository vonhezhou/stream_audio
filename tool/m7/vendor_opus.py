#!/usr/bin/env python3
"""Copy reviewed portable libopus sources identically into the platform packages.
No network access. Input is the unpacked official opus-1.6.1 release directory.
"""
import hashlib
import json
from pathlib import Path
import re
import shutil
import sys
import tarfile

root = Path(__file__).resolve().parents[2]
source = Path(sys.argv[1])
if source.name != 'opus-1.6.1':
    raise SystemExit('Expected unpacked opus-1.6.1')
archive = source.parent / 'opus-1.6.1.tar.gz'
archive_hash = '6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1'
if hashlib.sha256(archive.read_bytes()).hexdigest() != archive_hash:
    raise SystemExit('Official release archive checksum mismatch')
groups = {'opus_sources.mk': ['OPUS_SOURCES', 'OPUS_SOURCES_FLOAT'],
          'celt_sources.mk': ['CELT_SOURCES'],
          'silk_sources.mk': ['SILK_SOURCES', 'SILK_SOURCES_FLOAT']}
files = set()
for name, keys in groups.items():
    text = (source / name).read_text().replace('\\\n', ' ')
    for key in keys:
        line = re.search(r'^' + key + r'\s*=\s*(.*)$', text, re.M)
        if not line:
            raise SystemExit(f'Missing {key}')
        files.update(line.group(1).split())
for directory in ('include', 'src', 'silk', 'celt', 'dnn'):
    files.update(str(p.relative_to(source)) for p in (source / directory).rglob('*.h'))
files.update(['COPYING', 'AUTHORS'])
with tarfile.open(archive, 'r:gz') as release:
    for name in files:
        if release.extractfile('opus-1.6.1/' + name).read() != (source / name).read_bytes():
            raise SystemExit(f'Extracted source differs from release: {name}')
sources = sorted(p for p in files if p.endswith('.c'))
manifest = {'version': '1.6.1', 'url': 'https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz',
            'archiveSha256': archive_hash,
            'configuration': 'Portable float, no intrinsics/ASM, no DRED/OSCE/deep PLC, VAR_ARRAYS',
            'files': {p: hashlib.sha256((source / p).read_bytes()).hexdigest() for p in sorted(files)}}
for base in [root / 'packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/StreamAudioOpus',
             root / 'packages/stream_audio_android/android/src/main/cpp',
             root / 'packages/stream_audio_windows/windows/opus']:
    package_manifest = manifest
    if base.name == 'opus':
        package_manifest = dict(manifest, configuration=manifest['configuration'].replace('VAR_ARRAYS', 'USE_ALLOCA'))
    vendor = base / 'vendor'
    vendor.mkdir(parents=True, exist_ok=True)
    for name in sorted(files):
        dest = vendor / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source / name, dest)
    (base / 'include').mkdir(exist_ok=True)
    shutil.copyfile(root / 'tool/m7/native/stream_audio_opus.h', base / 'include/stream_audio_opus.h')
    shutil.copyfile(root / 'tool/m7/native/stream_audio_opus.c', base / 'stream_audio_opus.c')
    (base / 'vendor-manifest.json').write_text(json.dumps(package_manifest, indent=2) + '\n')
    (base / 'sources.cmake').write_text('set(OPUS_SOURCES\n' + ''.join(f'  vendor/{p}\n' for p in sources) + ')\n')
shutil.copyfile(root / 'tool/m7/native/opus_jni.c', root / 'packages/stream_audio_android/android/src/main/cpp/opus_jni.c')
print(f'Vendored {len(sources)} portable C sources and {len(files)} total upstream files per platform package')
