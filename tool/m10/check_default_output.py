"""在 CoreAudio API 边界注入设备事件；无需 Flutter、音频设备或虚拟驱动。"""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin'
output = ROOT / 'build/validation/m10/default-output-check'
output.parent.mkdir(parents=True, exist_ok=True)
subprocess.run([
    'swiftc', '-warnings-as-errors', '-module-cache-path', str(output.parent / 'swift-cache'),
    str(SOURCE / 'DefaultOutputObserver.swift'),
    str(ROOT / 'tool/m10/DefaultOutputObserverCheck.swift'), '-o', str(output),
], check=True)
subprocess.run([str(output)], check=True)
