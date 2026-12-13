#!/usr/bin/env bash
set -euo pipefail
umask 077
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
flutter_bin=${ROVE_FLUTTER_BIN:-"$repo_root/.rove/toolchains/flutter-3.35.7/bin/flutter"}
output=${1:-"$repo_root/dist/client"}
[[ ! -e "$output" ]] || { printf 'Output already exists: %s\n' "$output" >&2; exit 1; }
cd -- "$repo_root"
cargo build -p rove-ffi --release --target wasm32-unknown-unknown --locked --offline
(
  cd apps/mobile
  "$flutter_bin" build web --release --base-href /client/ --no-web-resources-cdn --pwa-strategy=none
)
mkdir -p -- "$output"
cp -a apps/mobile/build/web/. "$output/"
install -m 644 target/wasm32-unknown-unknown/release/rove_ffi.wasm "$output/rove_core.wasm"
(
  cd -- "$output"
  rg --files --hidden -g '!SHA256SUMS' -0 | LC_ALL=C sort -z | xargs -0 sha256sum > SHA256SUMS
)
printf 'Compiled Flutter client: %s\nServe with ROVE_CLIENT_DIR at /client/. Native device validation remains separate.\n' "$output"
