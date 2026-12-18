#!/usr/bin/env python3
"""Verify and vendor the two unmodified Ogg libraries and our shared adapter."""
import hashlib
import json
from pathlib import Path
import shutil
import sys
import tarfile

root = Path(__file__).resolve().parents[2]
sources = Path(sys.argv[1])
libraries = {
    'libogg-1.3.6': ('83e6704730683d004d20e21b8f7f55dcb3383cdf84c0daedf30bde175f774638',
        ['src/framing.c', 'src/bitwise.c', 'src/crctable.h', 'include/ogg/ogg.h', 'include/ogg/os_types.h', 'COPYING']),
    'opusfile-0.12': ('118d8601c12dd6a44f52423e68ca9083cc9f2bfe72da7a8c1acb22a80ae3550b',
        ['src/info.c', 'src/internal.c', 'src/internal.h', 'src/opusfile.c', 'src/stream.c', 'include/opusfile.h', 'COPYING', 'AUTHORS']),
}
for base in [root / 'packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/StreamAudioOpus',
             root / 'packages/stream_audio_android/android/src/main/cpp',
             root / 'packages/stream_audio_windows/windows/opus']:
    manifest = {}
    c_files = []
    for name, (checksum, files) in libraries.items():
        archive = sources / (name + '.tar.gz')
        assert hashlib.sha256(archive.read_bytes()).hexdigest() == checksum
        hashes = {}
        with tarfile.open(archive) as release:
            for file in files:
                data = release.extractfile(name + '/' + file).read()
                assert data == (sources / name / file).read_bytes()
                dest = base / 'ogg_vendor' / name / file
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(data)
                hashes[file] = hashlib.sha256(data).hexdigest()
                if file.endswith('.c'): c_files.append(str(dest.relative_to(base)))
        manifest[name] = {'archiveSha256': checksum, 'files': hashes}
    (base / 'ogg-vendor-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    (base / 'ogg_sources.cmake').write_text('set(OGG_SOURCES\n' + ''.join(f'  {p}\n' for p in c_files) + ')\n')
    # Portable generated type configuration for supported C99 Android/Apple ABIs.
    (base / 'ogg_vendor/libogg-1.3.6/include/ogg/config_types.h').write_text('''#ifndef SA_OGG_CONFIG_TYPES_H
#define SA_OGG_CONFIG_TYPES_H
#include <stdint.h>
typedef int16_t ogg_int16_t;
typedef uint16_t ogg_uint16_t;
typedef int32_t ogg_int32_t;
typedef uint32_t ogg_uint32_t;
typedef int64_t ogg_int64_t;
typedef uint64_t ogg_uint64_t;
#endif
''')
    shutil.copyfile(root / 'tool/m7/native/stream_audio_ogg.c', base / 'stream_audio_ogg.c')
    shutil.copyfile(root / 'tool/m7/native/stream_audio_ogg.h', base / 'include/stream_audio_ogg.h')
shutil.copyfile(root / 'tool/m7/native/ogg_jni.c', root / 'packages/stream_audio_android/android/src/main/cpp/ogg_jni.c')
