#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
src=packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin
out=build/validation/pcm_sequence
products="$PWD/example/build/macos/Build/Products/Debug"
mkdir -p "$out"
if [ "${1:-}" = "--check-short" ]; then
  swiftc tool/pcm_sequence/ReplayQueue.swift tool/pcm_sequence/ShortMp3.swift tool/pcm_sequence/ShortMp3Tests.swift -o "$out/short-check"
  "$out/short-check"
  exit 0
fi
sdk=$(cd "$(dirname "$(command -v flutter)")/.." && pwd -P)
framework="$sdk/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64"
requests=
source="$out/DecodedOutput.swift"
cat "$src/PcmOutput.swift" tool/pcm_sequence/BoundaryProbe.swift > "$source"
if [ "${1:-}" = "--soak" ]; then
  requests=${2:?Expected segment count}
  set --
  probe=DecodedProbe
  binary="$out/decoded-soak"
elif [ "${1:-}" = "--build-export" ]; then
  probe=ExportMp3
  binary="$out/ExportMp3"
  set -- -D MP3_EXPORT_PROBE tool/pcm_sequence/ReplayQueue.swift tool/pcm_sequence/ShortMp3.swift
elif [ "${1:-}" = "--build-format" ]; then
  set --
  probe=FormatProbe
  binary="$out/format-probe"
elif [ "${1:-}" = "--replay" ]; then
  set --
  probe=ReplayWindowProbe
  binary="$out/replay-window"
elif [ "${1:-}" = "--check-batches" ]; then
  set --
  probe=BatchProbe
  binary="$out/batches"
else
  set --
  probe=DecodedProbe
  binary="$out/decoded"
fi
swiftc -parse-as-library -D DECODED_PROBE "$@" -F "$framework" -framework FlutterMacOS -Xlinker -rpath -Xlinker "$framework" \
  -I "$src/../StreamAudioOpus/include" "$products/StreamAudioOpus.o" \
  "$source" "$src/NativeOutput.swift" "$src/OutputGuard.swift" "$src/DefaultOutputObserver.swift" \
  "$src/CompressedOutput.swift" "$src/AppleStreamParser.swift" "$src/EncodedPacket.swift" "$src/AacPackets.swift" \
  "tool/pcm_sequence/$probe.swift" -o "$binary"
if [ "$probe" = ExportMp3 ] || [ "$probe" = FormatProbe ]; then exit 0; fi
if [ "$probe" = BatchProbe ]; then exec "$binary"; fi
if [ "$probe" = ReplayWindowProbe ]; then
  for file in opus_independent_second.ogg opus_speech_8s.ogg; do
    "$binary" "example/assets/audio/$file"
  done
  exit 0
fi
if [ -n "${requests:-}" ]; then
  exec "$binary" --soak "$requests" "$PWD/build/validation/m6/sequence-fixtures.json"
fi
for kind in mp3 adts oggOpus; do
  echo "$kind"
  "$binary" "$kind" "$kind"
done
echo "mp3 -> adts"
"$binary" mp3 adts
