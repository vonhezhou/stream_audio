#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
src=packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin
out=build/validation/pcm_sequence
sdk=$(cd "$(dirname "$(command -v flutter)")/.." && pwd -P)
framework="$sdk/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64"
mkdir -p "$out"
probe=BoundaryProbe
if [ "${1:-}" = --offline ]; then
  probe=OfflineProbe
  out="$out/offline"
  mkdir -p "$out"
fi
if [ "${1:-}" = --stalled-write ]; then probe=StalledWriteProbe; fi
flag=
if [ "$probe" = OfflineProbe ]; then flag="-DTAIL_PROBE tool/m10/FakeProperties.swift"; fi
if [ "${1:-}" = --freeze ]; then probe=FreezeProbe; flag="-DSEQUENCE_NODE_CLOCK -DSEQUENCE_TIMING -DFREEZE_PROBE"; fi
if [ "${1:-}" = --tail ]; then
  flag=-DTAIL_PROBE
  if [ "${2:-}" = --stall ]; then flag=-DSEQUENCE_TIMING; fi
fi
if [ "${1:-}" = --recovery ]; then probe=RecoveryProbe; flag=tool/m10/FakeProperties.swift; fi
if [ "${1:-}" = --recovery-unmarked ]; then
  probe=RecoveryProbe
  flag=tool/m10/FakeProperties.swift
fi
if [ "${1:-}" = --engine ]; then probe=EngineProbe; flag="-DENGINE_OPEN_PROBE tool/m10/FakeProperties.swift"; fi
if [ "${1:-}" = --freeze-notification ]; then probe=FreezeNotificationProbe; fi
observer="$src/DefaultOutputObserver.swift"
if [ "${1:-}" = --route-timing ]; then
  out="$out/route-timing"
  mkdir -p "$out"
  flag="-O -DDECODED_PROBE tool/m10/FakeProperties.swift"
  sed '/let confirmingBoundary =/a\
    if confirmingBoundary { RouteTiming.calls.removeAll(keepingCapacity: true) }\
    let routeStart = RouteTiming.now()
  /if confirmingBoundary .*checkControlRoute/a\
    if confirmingBoundary { RouteTiming.save(routeStart, RouteTiming.now()) }
  /schedule(node, buffer, submitted)$/a\
      RouteTiming.writes.append(RouteTiming.now())
  ' "$src/PcmOutput.swift" > "$out/PcmOutput.swift"
  cat tool/pcm_sequence/BoundaryProbe.swift tool/pcm_sequence/RouteTimingProbe.swift >> "$out/PcmOutput.swift"
  # 在构建副本中分别计量设备、采样率、布局长度、布局内容的系统调用。
  awk '
    /private var checkUnsubscribed:/ {
      print "  var fullySubscribed: Bool { formats.count == 2 && formats.allSatisfy { $0.subscribed } }"
    }
    / = AudioObjectGetPropertyData(Size)?\(/ {
      ++n
      print "    let callStart" n " = RouteTiming.now()"
      print
      print "    RouteTiming.calls.append(RouteTiming.now() - callStart" n ")"
      next
    }
    { print }
    END { if (n != 4) exit 1 }
  ' "$observer" > "$out/DefaultOutputObserver.swift"
  observer="$out/DefaultOutputObserver.swift"
else
  cat "$src/PcmOutput.swift" "tool/pcm_sequence/$probe.swift" > "$out/PcmOutput.swift"
fi
swiftc $flag -parse-as-library -F "$framework" -framework FlutterMacOS -Xlinker -rpath -Xlinker "$framework" \
  "$out/PcmOutput.swift" "$src/NativeOutput.swift" "$src/OutputGuard.swift" "$observer" -o "$out/probe"
if [ "${1:-}" = --route-timing ]; then shift; exec "$out/probe" "$@"; fi
if [ "${1:-}" = --tail ]; then exec "$out/probe" "$@"; fi
if [ "$probe" = OfflineProbe ] && [ -z "${OFFLINE_REFILL:-}" ]; then
  OFFLINE_REFILL=0 "$out/probe"
  OFFLINE_REFILL=1 "$out/probe"
  exit 0
fi
if [ "$probe" = RecoveryProbe ]; then exec "$out/probe" "$1"; fi
if [ "$probe" = FreezeProbe ]; then exec "$out/probe" "${2:-direct}"; fi

"$out/probe"
if [ "$probe" = EngineProbe ]; then "$out/probe" --connected; fi
