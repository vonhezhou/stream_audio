"""Read driver JSON or Flutter logs for the Profile benchmark; retain every round."""
import json
from pathlib import Path
import sys

source, destination = map(Path, sys.argv[1:])
if source.suffix == '.json':
    report = json.loads(source.read_text())
else:
    line = next(line for line in source.read_text().splitlines() if 'M8_BENCHMARK ' in line)
    report = json.loads(line.split('M8_BENCHMARK ', 1)[1])
assert report['mode'] == 'profile' and len(report['results']) == 56
report['limitations'] = [
    'Dart preparation excludes native decoding/admission and frees FFI buffers outside timing.',
    'Admission uses paused PCM below capacity, with no rendering or capacity wait.',
    'No inference about playback CPU, power, or physical output latency.',
    'Sub-microsecond preparation samples round to zero; do not calculate speedups from them.',
]
destination.parent.mkdir(parents=True, exist_ok=True)
destination.write_text(json.dumps(report, indent=2) + '\n')
for scope in ('dartPreparation', 'nativeAdmission'):
    sizes = sorted({r['size'] for r in report['results'] if r['scope'] == scope})
    for size in sizes:
        parts = []
        for native in (False, True):
            rows = [r for r in report['results'] if r['scope'] == scope and r['size'] == size and r['native'] == native]
            parts.append({
                'native': native,
                'p50UsRange': [min(r['p50Us'] for r in rows), max(r['p50Us'] for r in rows)],
                'p95UsRange': [min(r['p95Us'] for r in rows), max(r['p95Us'] for r in rows)],
            })
        print(scope, size, json.dumps(parts))
