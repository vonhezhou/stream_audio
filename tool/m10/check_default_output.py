"""在 CoreAudio API 边界注入设备事件；无需 Flutter、音频设备或虚拟驱动。"""
from pathlib import Path
import argparse
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--system', action='store_true', help='另检查本机默认输出的格式属性和监听注册')
args = parser.parse_args()

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin'
output = ROOT / 'build/validation/m10/default-output-check'
output.parent.mkdir(parents=True, exist_ok=True)
subprocess.run([
    'swiftc', '-warnings-as-errors', '-module-cache-path', str(output.parent / 'swift-cache'),
    str(SOURCE / 'DefaultOutputObserver.swift'),
    str(ROOT / 'tool/m10/FakeProperties.swift'),
    str(ROOT / 'tool/m10/DefaultOutputObserverCheck.swift'), '-o', str(output),
], check=True)
subprocess.run([str(output)] + (['--system'] if args.system else []), check=True)
