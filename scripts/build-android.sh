#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
: "${ANDROID_HOME:?Set ANDROID_HOME to the Linux Android SDK directory}"
export ROVE_ANDROID_NDK="${ROVE_ANDROID_NDK:-$ANDROID_HOME/ndk/27.0.12077973}"
flutter="${ROVE_FLUTTER_BIN:-flutter}"
mode="${1:-debug}"
case "$mode" in
  release|debug) ;;
  *) echo "Usage: bash scripts/build-android.sh [debug|release]" >&2; exit 2 ;;
esac
for tool in cargo rustup "$flutter" unzip; do
  command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 1; }
done
[[ -x "$ROVE_ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android23-clang" ]] ||
  { echo "Install the Linux NDK or set ROVE_ANDROID_NDK" >&2; exit 1; }
rustup target add aarch64-linux-android
cargo fetch --locked --target aarch64-linux-android
bash scripts/build-native-client.sh android
cd apps/mobile
"$flutter" pub get --enforce-lockfile
"$flutter" build apk "--$mode" --target-platform android-arm64 --no-pub
apk="build/app/outputs/flutter-apk/app-$mode.apk"
unzip -tq "$apk" lib/arm64-v8a/librove_ffi.so
printf 'Android %s: %s/%s\n' "$mode" "$PWD" "$apk"
if [[ "$mode" == release ]]; then
  echo 'Unsigned APK. Sign with your release keystore before distribution.'
fi
