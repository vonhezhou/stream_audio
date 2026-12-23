#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
src=packages/stream_audio_linux/linux
vendor=packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/StreamAudioOpus/ogg_vendor
ogg="$vendor/libogg-1.3.6"
opusfile="$vendor/opusfile-0.12"
ffmpeg=$(brew --prefix ffmpeg)
opus=$(brew --prefix opus)
out="$PWD/build/validation/pcm_sequence"
mkdir -p "$out"
clang -dynamiclib -O2 -I"$ogg/include" -I"$opusfile/include" -I"$opus/include/opus" -I"$ffmpeg/include" \
  "$src/decoder.c" "$src/stream_audio_opus.c" "$src/stream_audio_ogg.c" \
  "$ogg/src/bitwise.c" "$ogg/src/framing.c" "$opusfile/src/info.c" "$opusfile/src/internal.c" \
  "$opusfile/src/opusfile.c" "$opusfile/src/stream.c" -L"$ffmpeg/lib" -lavcodec -lavutil -lswresample \
  -L"$opus/lib" -lopus -o "$out/libdesktop_sequence.dylib"
(
  cd packages/stream_audio_desktop
  flutter test --no-pub --dart-define=STREAM_AUDIO_DESKTOP_TEST_LIBRARY="$out/libdesktop_sequence.dylib" \
    tool/small_buffer_test.dart -r expanded
)
cd example
flutter test --no-pub --dart-define=STREAM_AUDIO_DESKTOP_TEST_LIBRARY="$out/libdesktop_sequence.dylib" \
  tool/desktop_sequence_test.dart -r expanded
if [ -n "${SOAK_BATCHES:-}" ]; then
  python3 ../tool/m6/build_sequence_soak.py --platform fixtures
  flutter test --no-pub --dart-define=STREAM_AUDIO_DESKTOP_TEST_LIBRARY="$out/libdesktop_sequence.dylib" \
    --dart-define=SOAK_BATCHES="$SOAK_BATCHES" tool/desktop_sequence_soak_test.dart -r expanded
fi
