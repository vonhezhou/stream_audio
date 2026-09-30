#!/usr/bin/env python3
"""Run the host-only libogg probe against generated audio and damaged variants."""
import hashlib
import json
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[2]
work = root / 'build/validation/m7'
rows = []
fixtures = []
for channels in (1, 2):
    source = work / f'ogg-{channels}.ogg'
    subprocess.run([
        'ffmpeg', '-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i',
        'sine=frequency=440:sample_rate=48000:duration=0.3', '-ac', str(channels),
        '-c:a', 'libopus', '-fflags', '+bitexact', '-flags:a', '+bitexact',
        '-y', str(source)], check=True)
    data = source.read_bytes()
    fixtures.append({'channels': channels, 'sha256': hashlib.sha256(data).hexdigest()})
    corrupt = bytearray(data)
    corrupt[-1] ^= 1  # invalidates the last page checksum
    variants = {'complete': data, 'truncated': data[:-1], 'crc': bytes(corrupt),
                'chained': data + data, 'trailing_byte': data + b'\x00'}
    expected = {'complete': 'complete', 'truncated': 'truncated', 'crc': 'sync_loss',
                'chained': 'trailing_stream', 'trailing_byte': 'truncated'}
    reference = None
    for variant, contents in variants.items():
        path = work / f'ogg-{channels}-{variant}.ogg'
        path.write_bytes(contents)
        for chunk in (1, 17, 511, 8192):
            record = json.loads(subprocess.check_output(
                [str(work / 'ogg-probe'), str(path), str(chunk)], text=True))
            assert record['status'] == expected[variant], (variant, record)
            if variant == 'complete':
                signature = tuple(record[k] for k in ('pages', 'packets', 'packetHash', 'lastGranule'))
                if reference is None:
                    reference = signature
                assert signature == reference
                assert record['packets'] == 18 and record['lastGranule'] == 14712
            rows.append(dict(channels=channels, variant=variant, chunk=chunk, **record))
result = {
    'scope': 'Host libogg demux only; no production Ogg input or Opus trimming claim',
    'libogg': '1.3.6',
    'archiveSha256': '83e6704730683d004d20e21b8f7f55dcb3383cdf84c0daedf30bde175f774638',
    'sanitizers': ['address', 'undefined'],
    'ffmpegVersion': subprocess.check_output(['ffmpeg', '-version'], text=True).splitlines()[0],
    'fixtures': fixtures, 'cases': rows,
}
print(json.dumps(result, indent=2))
