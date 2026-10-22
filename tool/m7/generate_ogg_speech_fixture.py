#!/usr/bin/env python3
"""从已有固定 MiMo 测试语音派生起播后欠载回归样本，普通测试无需 FFmpeg。"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--overwrite", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    source = root / "example/assets/fixtures/mimo/long_continuous/manifest.json"
    manifest = json.loads(source.read_text())
    if (manifest["format"], manifest["sampleRateHz"], manifest["channels"], manifest["bitsPerSample"]) != ("pcm", 24000, 1, 16):
        parser.error("Source must be mono PCM s16le at 24 kHz")
    pcm = b"".join((source.parent / c["file"]).read_bytes() for c in manifest["chunks"])
    prefix = pcm[:8 * 24000 * 2]
    if len(prefix) != 8 * 24000 * 2:
        parser.error("Source must contain at least eight seconds")
    target = root / "example/assets/audio/opus_speech_8s.ogg"
    if target.exists() and not args.overwrite:
        parser.error("Fixture exists; pass --overwrite to regenerate")
    subprocess.run([
        args.ffmpeg, "-hide_banner", "-loglevel", "error", "-y",
        "-f", "s16le", "-ar", "24000", "-ac", "1", "-i", "pipe:0",
        "-map_metadata", "-1", "-c:a", "libopus", "-b:a", "48000",
        "-ar", "48000", "-ac", "1", "-page_duration", "200000", "-f", "ogg", str(target),
    ], input=prefix, check=True)
    metadata = {
        "type": "transcoded",
        "source": "../fixtures/mimo/long_continuous/manifest.json",
        "sourcePcmSha256": hashlib.sha256(pcm).hexdigest(),
        "selectedPcmSha256": hashlib.sha256(prefix).hexdigest(),
        "selection": "first 8 seconds, no padding or repetition",
        "generator": "tool/m7/generate_ogg_speech_fixture.py",
        "encoder": "FFmpeg 7.1 libopus, 48 kbps, 48 kHz mono, 200 ms Ogg pages",
        "expectedFrames": 384000, "expectedPositionUs": 8000000,
        "capturedSourceOn": "2026-10-21",
    }
    target.with_suffix(".json").write_text(json.dumps(metadata, indent=2) + "\n")
    print(f"Wrote {target.name}: {target.stat().st_size} bytes")


if __name__ == "__main__":
    main()
