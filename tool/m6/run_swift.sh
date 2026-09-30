#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
out=build/validation/m6
source=packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin/CompressedFramer.swift
mkdir -p "$out"
# Read baseline without modifying the checkout or any uncommitted source.
git show "${M6_BASE_REF:-85bdcdf}:$source" > "$out/CompressedFramer-before.swift"
swiftc -O -module-cache-path "$out/swift-cache" "$out/CompressedFramer-before.swift" \
  tool/m6/FramerBenchmark.swift -o "$out/framer-before"
swiftc -O -module-cache-path "$out/swift-cache" "$source" \
  tool/m6/FramerBenchmark.swift -o "$out/framer-after"
"$out/framer-before" . "${M6_ROUNDS:-1000}" > "$out/swift-before.jsonl"
"$out/framer-after" . "${M6_ROUNDS:-1000}" > "$out/swift-after.jsonl"
python3 tool/m6/compare.py "$out/swift-before.jsonl" "$out/swift-after.jsonl"
swiftc -O -module-cache-path "$out/swift-cache" "$source" \
  tool/m6/FramerRingCheck.swift -o "$out/ring-check"
"$out/ring-check"
swiftc -O -module-cache-path "$out/swift-cache" "$source" \
  tool/m3/FramerCheck.swift -o "$out/framer-check"
"$out/framer-check" .
