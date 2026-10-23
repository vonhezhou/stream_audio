#!/usr/bin/env bash
set -euo pipefail

m9_android_dir="$(cd "$(dirname "$0")" && pwd)"
m9_repo_dir="$(cd "$m9_android_dir/../../.." && pwd)"

if [[ -z "${ANDROID_HOME:-}" && -f "$m9_repo_dir/example/android/local.properties" ]]; then
  while IFS='=' read -r key value; do
    if [[ "$key" == "sdk.dir" ]]; then export ANDROID_HOME="$value"; fi
  done < "$m9_repo_dir/example/android/local.properties"
fi
if [[ -z "${JAVA_HOME:-}" && -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]]; then
  export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
fi

"$m9_repo_dir/example/android/gradlew" -p "$m9_android_dir" --console=plain assembleDebug
printf '\n%s\n' "$m9_android_dir/app/build/outputs/apk/debug/app-debug.apk"
