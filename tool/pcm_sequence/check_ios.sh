#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
sim=${SIMULATOR_UDID:?Set SIMULATOR_UDID to a booted iOS simulator}
src=packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin
out="$PWD/build/validation/pcm_sequence/ios"
if [ "${1:-}" = --soak ]; then out="$out/soak"; fi
sdk=$(cd "$(dirname "$(command -v flutter)")/.." && pwd -P)
framework="$sdk/bin/cache/artifacts/engine/ios/Flutter.xcframework/ios-arm64_x86_64-simulator"
mkdir -p "$out"
probe=BoundaryProbe
if [ "${1:-}" = --stalled-write ]; then probe=StalledWriteProbe; fi
flag=
if [ "${1:-}" = --offline-notification ]; then probe=OfflineProbe; flag=-DTAIL_PROBE; fi
if [ "${1:-}" = --freeze ]; then probe=FreezeProbe; flag="-DSEQUENCE_NODE_CLOCK -DSEQUENCE_TIMING -DFREEZE_PROBE"; fi
if [ "${1:-}" = --tail ]; then
  flag=-DTAIL_PROBE
  if [ "${2:-}" = --stall ]; then flag=-DSEQUENCE_TIMING; fi
fi
if [ "${1:-}" = --engine ]; then probe=EngineProbe; flag=-DENGINE_OPEN_PROBE; fi
if [ "${1:-}" = --freeze-notification ]; then probe=FreezeNotificationProbe; fi
cat "$src/PcmOutput.swift" "tool/pcm_sequence/$probe.swift" > "$out/PcmOutput.swift"
compile_probe() {
  xcrun --sdk iphonesimulator swiftc -parse-as-library -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target "$(uname -m)-apple-ios15.0-simulator" -F "$framework" -framework Flutter -Xlinker -rpath -Xlinker "$framework" \
    "$out/PcmOutput.swift" "$src/NativeOutput.swift" "$src/OutputGuard.swift" "$@"
}
if [ "${1:-}" = --build-format ]; then
  compile_probe -D DECODED_PROBE -I "$src/../StreamAudioOpus/include" example/build/ios/Debug-iphonesimulator/StreamAudioOpus.o \
    "$src/CompressedOutput.swift" "$src/AppleStreamParser.swift" "$src/EncodedPacket.swift" "$src/AacPackets.swift" \
    tool/pcm_sequence/FormatProbe.swift -o "$out/format-probe"
  exit 0
fi
if [ "${1:-}" != --soak ] && [ "${1:-}" != --replay ] && [ "${1:-}" != --check-batches ]; then
  compile_probe $flag -o "$out/pcm"
  if [ "$probe" = OfflineProbe ]; then
    export SIMCTL_CHILD_OFFLINE_NOTIFY=1 SIMCTL_CHILD_OFFLINE_REFILL=0
    exec xcrun simctl spawn "$sim" "$out/pcm"
  fi
  if [ "$probe" = FreezeNotificationProbe ] || [ "$probe" = StalledWriteProbe ]; then exec xcrun simctl spawn "$sim" "$out/pcm"; fi
  if [ "${1:-}" = --tail ]; then exec xcrun simctl spawn "$sim" "$out/pcm" "$@"; fi
  if [ "$probe" = FreezeProbe ]; then exec xcrun simctl spawn "$sim" "$out/pcm" "${2:-direct}"; fi
  xcrun simctl spawn "$sim" "$out/pcm"
  if [ "$probe" = EngineProbe ]; then exec xcrun simctl spawn "$sim" "$out/pcm" --connected; fi
fi
decoded=DecodedProbe
if [ "${1:-}" = --check-batches ]; then decoded=BatchProbe; fi
if [ "${1:-}" = --replay ]; then decoded=ReplayWindowProbe; fi
compile_probe -D DECODED_PROBE -I "$src/../StreamAudioOpus/include" example/build/ios/Debug-iphonesimulator/StreamAudioOpus.o \
  "$src/CompressedOutput.swift" "$src/AppleStreamParser.swift" "$src/EncodedPacket.swift" "$src/AacPackets.swift" \
  "tool/pcm_sequence/$decoded.swift" -o "$out/decoded"
if [ "${1:-}" = --check-batches ]; then
  exec xcrun simctl spawn "$sim" "$out/decoded" "$PWD/example/assets/audio"
fi
if [ "${1:-}" = --replay ]; then
  for file in opus_independent_second.ogg opus_speech_8s.ogg; do
    xcrun simctl spawn "$sim" "$out/decoded" "$PWD/example/assets/audio/$file"
  done
  exit 0
fi
if [ "${1:-}" = --soak ]; then
  exec xcrun simctl spawn "$sim" "$out/decoded" --soak "${2:?Expected segment count}" "$PWD/build/validation/m6/sequence-fixtures.json"
fi
for kind in mp3 adts oggOpus; do
  echo "$kind"
  xcrun simctl spawn "$sim" "$out/decoded" "$kind" "$kind" "$PWD/example/assets/audio"
done
echo "mp3 -> adts"
xcrun simctl spawn "$sim" "$out/decoded" mp3 adts "$PWD/example/assets/audio"
