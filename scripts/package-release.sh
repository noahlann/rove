#!/usr/bin/env bash
# Assemble only prebuilt, allow-listed release artifacts. Never archive a checkout.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
version=$(awk '/^version = / {gsub(/"/,"",$3);print $3;exit}' Cargo.toml)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
tag="${ROVE_RELEASE_TAG:-v$version}"
[[ "$tag" == "v$version" || ( "${tag%+install.*}" == "v$version" && "$tag" =~ \+install\.[1-9][0-9]*$ ) ]]
out="${ROVE_RELEASE_DIR:-$PWD/dist/$tag}"
client="${ROVE_CLIENT_BUILD_DIR:-$PWD/dist/client}"
mkdir -p "$out"
stage=$(mktemp -d "$out/.packages.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
(cd "$client" && sha256sum -c --status SHA256SUMS)
for arch in x86_64 aarch64; do
  label=x64
  if [[ $arch == aarch64 ]]; then label=arm64; fi
  name="rove-$version-linux-$label"
  dest="$stage/$name"
  mkdir -p "$dest"
  install -m755 "target/$arch-unknown-linux-gnu/release/rove-daemon" "$dest/"
  cp --parents rove LICENSE README.md README.zh-CN.md docs/build.md config/{desktop,service}.env.example apps/mobile/ohos/AppScope/app.json5 \
    scripts/{rove-desktop,rove-service.mjs,rove-update.mjs,desktop-service.mjs,rove-cli,Rove.cmd,run-emulator.mjs,rove-hooks.mjs,rove-hook.mjs,rove-permission.mjs} \
    apps/web/vendor/{xterm,marked,highlight,dompurify}/LICENSE apps/web/vendor/dompurify/LICENSE-MPL "$dest"
  node --input-type=module -e '
    import {sourceRelease, version} from "./scripts/rove-update.mjs";
    const [tag, arch] = process.argv.slice(1);
    version(tag);
    console.log(JSON.stringify({tag,arch,schema:sourceRelease(".").schema}));
  ' "$tag" "$label" > "$dest/release.json"
  cp -a "$client" "$dest/client"
  tar -czf "$stage/$name.tar.gz" --owner=0 --group=0 -C "$stage" "$name"
  mv "$stage/$name.tar.gz" "$out/"
done
(
  cd "$out"
  shopt -s nullglob
  sha256sum rove-"$version"-*.{apk,hap,tar.gz} > SHA256SUMS
)
