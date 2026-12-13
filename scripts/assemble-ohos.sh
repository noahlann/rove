#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
flutter="${ROVE_OHOS_FLUTTER:-$root/.rove/toolchains/flutter-ohos-3.35.7/bin/flutter}"
[[ "$flutter" = /* && -x "$flutter" ]] || { echo 'Set ROVE_OHOS_FLUTTER to the absolute path of the OHOS flutter executable.' >&2; exit 1; }
src="$root/apps/mobile"
case "${1:-x64}" in
  x64) platform=ohos-x64; export ROVE_OHOS_ARCH=x86_64 ;;
  arm64) platform=ohos-arm64; export ROVE_OHOS_ARCH=aarch64 ;;
  *) exit 2 ;;
esac
cd "$root"
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_OHOS_LINKER="$root/scripts/ohos-linker-wsl.sh"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$root/scripts/ohos-linker-wsl.sh"
cargo build --release --offline --locked -p rove-ffi --target "$ROVE_OHOS_ARCH-unknown-linux-ohos" -j2
stage="$root/.rove/ohos-assemble"
mkdir -p "$stage"
cd "$stage"
cp "$src"/pubspec.{yaml,lock} .
for dir in lib assets test; do
  ln -sfnT "$src/$dir" "$dir"
done
# xterm 4.0.0 predates TargetPlatform.ohos. Never patch the shared Pub cache.
pkg="${PUB_CACHE:-$HOME/.pub-cache}/hosted/pub.dev/xterm-4.0.0"
mkdir -p xterm
cp -R "$pkg/lib" "$pkg/pubspec.yaml" "$pkg/LICENSE" xterm/
shortcut=xterm/lib/src/ui/shortcut/shortcuts.dart
grep -q 'case TargetPlatform.android:' "$shortcut"
sed -i '/case TargetPlatform.android:/a\    case TargetPlatform.ohos:' "$shortcut"
printf 'dependency_overrides:\n  xterm:\n    path: xterm\n' > pubspec_overrides.yaml
"$flutter" pub get --offline
"$flutter" assemble --output="build/rove-$platform" -dTargetFile=lib/main.dart \
  -dTargetPlatform="$platform" -dBuildMode=release -dTreeShakeIcons=true \
  "ohos_aot_bundle_release_$platform"
