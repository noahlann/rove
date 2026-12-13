#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -gt 1 || ${1:-} == --help ]]; then
  printf 'Usage: bash scripts/package-daemon.sh [OUTPUT_DIRECTORY]\nPackages the native Linux server and embedded Web; does not install or start it.\n'
  if [[ $# -eq 1 && $1 == --help ]]; then exit 0; else exit 1; fi
fi

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
output_directory=${1:-"$repo_root/dist"}
mkdir -p -- "$output_directory"
output_directory=$(cd -- "$output_directory" && pwd)
host_target=$(rustc -vV | sed -n 's/^host: //p')
case "$host_target" in
  *-unknown-linux-gnu) ;;
  *) printf 'This foundation packager supports a native Linux GNU host only.\n' >&2; exit 1 ;;
esac
source_epoch=${SOURCE_DATE_EPOCH:-$(git -C "$repo_root" show -s --format=%ct HEAD 2>/dev/null || printf '0')}
client_directory=${ROVE_CLIENT_BUILD_DIR:-}
client_digest=not_included
if [[ -n "$client_directory" ]]; then
  [[ $client_directory == /* && -f "$client_directory/index.html" && -f "$client_directory/rove_core.wasm" && -f "$client_directory/SHA256SUMS" ]] || { printf 'ROVE_CLIENT_BUILD_DIR must be an absolute verified client package directory.\n' >&2; exit 1; }
  (cd -- "$client_directory" && sha256sum --check --status SHA256SUMS)
  client_digest=$(sha256sum "$client_directory/SHA256SUMS" | cut -d ' ' -f 1)
fi
[[ $source_epoch =~ ^[0-9]+$ ]] || { printf 'SOURCE_DATE_EPOCH must be an integer.\n' >&2; exit 1; }
staging_directory=$(mktemp -d "$output_directory/.rove-package.XXXXXX")
trap 'rm -rf -- "$staging_directory"' EXIT

cd -- "$repo_root"
{
  printf '%s\0' Cargo.toml Cargo.lock rust-toolchain.toml scripts/package-daemon.sh \
    scripts/backup-foundation.sh scripts/restore-backup.sh scripts/rove-hook.mjs scripts/rove-permission.mjs deploy/linux/rove.service deploy/linux/daemon.env.example packaging/README.md
  printf '%s\0' scripts/package-client.sh scripts/build-native-client.sh
  rg --files -0 crates apps/web apps/mobile design/assets
} | LC_ALL=C sort -z | xargs -0 sha256sum > "$staging_directory/SOURCE_FILES.sha256"
source_digest=$(sha256sum "$staging_directory/SOURCE_FILES.sha256" | cut -d ' ' -f 1)
source_commit=$(git rev-parse --verify HEAD 2>/dev/null || printf 'uncommitted')
source_state=clean
if [[ -n $(git status --porcelain --untracked-files=normal -- Cargo.toml Cargo.lock rust-toolchain.toml crates scripts deploy packaging) ]]; then
  source_state=dirty
fi
version=$(awk '/^\[workspace.package\]/{section=1;next} /^\[/{section=0} section && /^version = / {gsub(/"/, "", $3); print $3; exit}' Cargo.toml)
[[ -n $version ]] || { printf 'Workspace version was not found.\n' >&2; exit 1; }
package_digest=$(printf '%s\n%s\n' "$source_digest" "$client_digest" | sha256sum | cut -d ' ' -f 1)
package_name="rove-server-web-$version-$host_target-${package_digest:0:12}"
archive="$output_directory/$package_name.tar.gz"
[[ ! -e $archive && ! -e $archive.sha256 ]] || { printf 'Package already exists: %s\n' "$archive" >&2; exit 1; }

target_directory=${ROVE_TARGET_DIR:-"$repo_root/target"}
[[ $target_directory == /* ]] || { printf 'ROVE_TARGET_DIR must be absolute.\n' >&2; exit 1; }
CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-2} cargo build -p rove-daemon --release --locked --offline \
  --target "$host_target" --target-dir "$target_directory"

package_directory="$staging_directory/$package_name"
mkdir -p -- "$package_directory/deploy" "$package_directory/tools"
if [[ -n "$client_directory" ]]; then cp -a -- "$client_directory" "$package_directory/client"; fi
install -m 755 "$target_directory/$host_target/release/rove-daemon" "$package_directory/rove-daemon"
install -m 644 deploy/linux/rove.service deploy/linux/daemon.env.example "$package_directory/deploy/"
install -m 755 scripts/backup-foundation.sh "$package_directory/tools/backup-foundation.sh"
install -m 755 scripts/restore-backup.sh scripts/rove-hook.mjs scripts/rove-permission.mjs "$package_directory/tools/"
install -m 644 apps/web/vendor/xterm/LICENSE "$package_directory/XTERM-LICENSE"
install -m 644 apps/web/vendor/marked/LICENSE "$package_directory/MARKED-LICENSE"
install -m 644 apps/web/vendor/dompurify/LICENSE "$package_directory/DOMPURIFY-LICENSE"
install -m 644 apps/web/vendor/dompurify/LICENSE-MPL "$package_directory/DOMPURIFY-LICENSE-MPL"
install -m 644 apps/web/vendor/highlight/LICENSE "$package_directory/HIGHLIGHT-LICENSE"
install -m 644 packaging/README.md "$package_directory/README.md"
mv -- "$staging_directory/SOURCE_FILES.sha256" "$package_directory/"
{
  printf 'kind=rove-server-web\nversion=%s\ntarget=%s\n' "$version" "$host_target"
  printf 'source_commit=%s\nsource_state=%s\nsource_sha256=%s\n' "$source_commit" "$source_state" "$source_digest"
  printf 'protocol_major=1\nschema_min=1\nschema_max=10\nmobile_device_verified=false\n'
  printf 'source_date_epoch=%s\ncargo_lock_sha256=%s\n' "$source_epoch" "$(sha256sum Cargo.lock | cut -d ' ' -f 1)"
  printf 'flutter_client_sha256=%s\n' "$client_digest"
  rustc -vV
  cargo --version
} > "$package_directory/build-manifest.txt"
(
  cd -- "$package_directory"
  sha256sum rove-daemon README.md SOURCE_FILES.sha256 build-manifest.txt \
    deploy/rove.service deploy/daemon.env.example tools/backup-foundation.sh tools/restore-backup.sh tools/rove-hook.mjs tools/rove-permission.mjs XTERM-LICENSE MARKED-LICENSE DOMPURIFY-LICENSE DOMPURIFY-LICENSE-MPL HIGHLIGHT-LICENSE > SHA256SUMS
  if [[ -d client ]]; then rg --files -0 --hidden client | LC_ALL=C sort -z | xargs -0 sha256sum >> SHA256SUMS; fi
)
tar --sort=name --mtime="@$source_epoch" --owner=0 --group=0 --numeric-owner \
  -C "$staging_directory" -cf - "$package_name" | gzip -n > "$staging_directory/artifact.tar.gz"
ln -- "$staging_directory/artifact.tar.gz" "$archive"
(
  cd -- "$output_directory"
  sha256sum "$package_name.tar.gz" > "$staging_directory/archive.sha256"
)
ln -- "$staging_directory/archive.sha256" "$archive.sha256"
printf 'Rove server package: %s\nSource state: %s (%s)\n' "$archive" "$source_state" "$source_commit"
