#!/bin/sh
# macOS 上使用临时动态库运行生产 Dart FFI 和桌面 worker。不会调用系统音频设备。
set -eu
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -f "$out"/stream_audio_route.dll "$out"/winmm.dll "$out"/freeze; rmdir "$out"' EXIT
clang -Wall -Werror -dynamiclib tool/m10/freeze_stub.c -o "$out/stream_audio_route.dll"
ln -s stream_audio_route.dll "$out/winmm.dll"
dart compile exe -p .dart_tool/package_config.json packages/stream_audio_windows/tool/freeze_probe.dart -o "$out/freeze"
DYLD_LIBRARY_PATH="$out" "$out/freeze"
