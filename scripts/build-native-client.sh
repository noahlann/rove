#!/usr/bin/env bash
set -euo pipefail
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$repo_root"
case ${1:-} in
  ohos)
    : "${ROVE_OHOS_LINKER:?Set the SDK aarch64 OHOS clang linker wrapper}"
    [[ -x "$ROVE_OHOS_LINKER" ]] || { printf 'OHOS linker is not executable.\n' >&2; exit 1; }
    CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$ROVE_OHOS_LINKER" cargo build -p rove-ffi --release --target aarch64-unknown-linux-ohos --locked --offline
    destination=apps/mobile/ohos/entry/libs/arm64-v8a
    mkdir -p -- "$destination"
    install -m 644 target/aarch64-unknown-linux-ohos/release/librove_ffi.so "$destination/librove_ffi.so"
    ;;
  android)
    : "${ROVE_ANDROID_NDK:?Set the Android NDK directory}"
    linker="$ROVE_ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android23-clang"
    [[ -x "$linker" ]] || { printf 'Android API 23 arm64 NDK linker was not found.\n' >&2; exit 1; }
    CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$linker" cargo build -p rove-ffi --release --target aarch64-linux-android --locked --offline
    destination=apps/mobile/android/app/src/main/jniLibs/arm64-v8a
    mkdir -p -- "$destination"
    install -m 644 target/aarch64-linux-android/release/librove_ffi.so "$destination/librove_ffi.so"
    ;;
  *) printf 'Usage: bash scripts/build-native-client.sh ohos|android\nRequires the matching Rust target and the installed native SDK linker.\n' >&2; exit 1 ;;
esac
printf 'Native Rust library: %s/librove_ffi.so\nBuild and sign the Flutter host with its pinned SDK next.\n' "$destination"
