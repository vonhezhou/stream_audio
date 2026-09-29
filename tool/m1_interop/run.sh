#!/bin/bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(cd "$source_dir/../.." && pwd)"
gradle_bin="${STREAM_AUDIO_GRADLE:-$repo_dir/example/android/gradlew}"
if [ ! -x "$gradle_bin" ]; then
  printf 'Missing Gradle wrapper. Set STREAM_AUDIO_GRADLE to an absolute Gradle 9.3.1 executable path.\n' >&2
  exit 1
fi
probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/stream-audio-interop.XXXXXX")"
cp -R "$source_dir/native" "$source_dir/tool" "$probe_dir/"
cp "$source_dir/pubspec.yaml" "$source_dir/pubspec.lock" "$probe_dir/"
mkdir -p "$probe_dir/build" "$probe_dir/lib"
cd "$probe_dir"
export PUB_HOSTED_URL=https://pub.dev
printf 'Probe files and logs: %s\n' "$probe_dir"
trap 'printf "Probe failed; inspect logs in %s/build\n" "$probe_dir" >&2' ERR

dart pub get --enforce-lockfile > build/pub.log 2>&1
swiftc native/Probe.swift -module-name StreamAudioProbe -emit-library \
  -o build/libStreamAudioProbe.dylib -emit-objc-header-path build/Probe.h
dart run tool/swift_bindings.dart > build/ffigen.log 2>&1
dart run tool/run_swift.dart

"$gradle_bin" -p "$probe_dir/native" \
  compileKotlin runtimeJars --console=plain > build/kotlin.log 2>&1
dart run tool/kotlin_bindings.dart > build/jnigen.log 2>&1
dart run jni:setup > build/jni-setup.log 2>&1
dart run tool/run_kotlin.dart

dart run pigeon --input tool/pigeon_api.dart > build/pigeon.log 2>&1
swiftc build/pigeon/Probe.swift -module-name PigeonProbe -emit-library \
  -o build/libPigeonProbe.dylib
printf 'Pigeon FFI generation and Swift compilation PASS\n'
printf 'All standalone probes passed. This does not validate Flutter host integration or playback.\n'
