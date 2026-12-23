#!/bin/sh
# 用与 Linux flutter_tester 同版本的 Flutter SDK 构建无界面测试入口。
set -eu
: "${FLUTTER_ROOT:?Set FLUTTER_ROOT to the matching SDK}"
: "${1:?Usage: build_pulse_kernel.sh OUTPUT_DIRECTORY [ROUNDS] [SOAK_COUNT]}"
mkdir -p "$1"
out=$(cd "$1" && pwd)
cd "$(dirname "$0")/../.."
cache="$FLUTTER_ROOT/bin/cache"
for mode in FREEZE SUITE SOAK PCM WAVE DECODED; do
  wave=
  flag=$mode
  pcm=false
  case "$mode" in
    WAVE|DECODED)
      [ -f "$out/decoded.json" ] || continue
      if [ "$mode" = DECODED ]; then
        wave="-DWAVE_FILES=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["WAVE_FILES"])' "$out/decoded.json")"
      fi
      ;;
    SOAK|PCM)
      [ -n "${3:-}" ] || continue
      flag=SOAK
      if [ "$mode" = PCM ]; then pcm=true; fi
      ;;
  esac
  "$cache/dart-sdk/bin/dartaotruntime" \
    "$cache/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot" \
    --sdk-root "$cache/artifacts/engine/common/flutter_patched_sdk/" \
    --target=flutter --packages "$PWD/.dart_tool/package_config.json" \
    --output-dill "$out/$mode.dill" "-DPULSE_$flag=true" "-DPULSE_ROUNDS=${2:-8}" \
    ${wave:+"$wave"} "-DSOAK_BATCHES=${3:-3}" "-DSOAK_PCM=$pcm" -DSOAK_FIXTURES=sequence-fixtures.json \
    -DFLUTTER_TEST=true -DINTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false \
    example/tool/pulse_linux_headless.dart
done
