"""Compile the production mailbox with ASan/UBSan, and check platform parity."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[2]
DARWIN = ROOT / 'packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/StreamAudioOpus'
ANDROID = ROOT / 'packages/stream_audio_android/android/src/main/cpp'
for file in ('stream_audio_data.c', 'include/stream_audio_data.h'):
    assert (DARWIN / file).read_bytes() == (ANDROID / file).read_bytes(), file
output = ROOT / 'build/validation/m8/data-check'
output.parent.mkdir(parents=True, exist_ok=True)
subprocess.run(['clang', '-std=c11', '-Wall', '-Wextra', '-Werror', '-g',
                '-fsanitize=address,undefined', '-pthread', '-I', str(DARWIN / 'include'),
                str(DARWIN / 'stream_audio_data.c'), str(ROOT / 'tool/m8/data_check.c'),
                '-o', str(output)], check=True)
subprocess.run([str(output)], check=True)
subprocess.run(['clang', '-std=c11', '-dynamiclib', '-pthread', '-I', str(DARWIN / 'include'),
                str(DARWIN / 'stream_audio_data.c'), '-o', str(output.parent / 'libdata.dylib')], check=True)
