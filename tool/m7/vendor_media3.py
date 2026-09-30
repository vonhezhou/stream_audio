#!/usr/bin/env python3
"""Reproduce two renamed Media3 1.9.3 classes with a pre-allocation ID3 cap."""
import hashlib
import json
from pathlib import Path
import sys
import zipfile

root = Path(__file__).resolve().parents[2]
sources = Path(sys.argv[1])
archive = sources / 'media3-extractor-1.9.3-sources.jar'
checksum = '59a1459d453b3dfce937f9bb857d5544758a9a9138633005c6c4436fcdcb581d'
assert hashlib.sha256(archive.read_bytes()).hexdigest() == checksum
base = root / 'packages/stream_audio_android/android'
files = {}
with zipfile.ZipFile(archive) as upstream:
    for name in ['mp3/Mp3Extractor', 'Id3Peeker']:
        path = 'androidx/media3/extractor/' + name + '.java'
        data = upstream.read(path)
        text = data.decode().replace('Mp3Extractor', 'BoundedMp3Extractor').replace('Id3Peeker', 'BoundedId3Peeker')
        text = text.replace('package androidx.', '// stream_audio: renamed to coexist with upstream; ID3 allocation cap below.\npackage androidx.', 1)
        if name == 'Id3Peeker':
            before = '      int tagLength = ID3_HEADER_LENGTH + framesLength;'
            after = before + '''
      // stream_audio resource budget; no change to ID3 syntax or decoding.
      if (tagLength > 262144 || (long) peekedId3Bytes + tagLength > 262144) {
        throw new LimitExceededException();
      }'''
            assert text.count(before) == 1
            text = text.replace(before, after)
            text = text.replace('  private final ParsableByteArray scratch;', '''  public static final class LimitExceededException extends IOException {
    public LimitExceededException() { super("ID3 metadata exceeds 256 KiB"); }
  }

  private final ParsableByteArray scratch;''')
        target = base / 'src/main/java' / path.replace('Mp3Extractor', 'BoundedMp3Extractor').replace('Id3Peeker', 'BoundedId3Peeker')
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
        files[path] = {'upstreamSha256': hashlib.sha256(data).hexdigest(),
                       'patchedSha256': hashlib.sha256(text.encode()).hexdigest()}
license_data = (sources / 'media3-LICENSE').read_bytes()
assert hashlib.sha256(license_data).hexdigest() == 'cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30'
target = base / 'third_party/media3'
target.mkdir(parents=True, exist_ok=True)
(target / 'LICENSE').write_bytes(license_data)
(target / 'manifest.json').write_text(json.dumps({'version': '1.9.3', 'archiveSha256': checksum,
    'source': 'https://dl.google.com/dl/android/maven2/androidx/media3/media3-extractor/1.9.3/media3-extractor-1.9.3-sources.jar',
    'licenseSha256': hashlib.sha256(license_data).hexdigest(), 'files': files}, indent=2) + '\n')
