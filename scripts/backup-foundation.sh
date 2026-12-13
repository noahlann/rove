#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 2 || ${1:-} == --help ]]; then
  printf 'Usage: bash scripts/backup-foundation.sh DATABASE OUTPUT_DIRECTORY\nCreates a private schema-v1 through v10 snapshot including ready immutable artifacts. Does not include native Codex rollouts or credentials.\n'
  if [[ ${1:-} == --help ]]; then exit 0; else exit 1; fi
fi
command -v sqlite3 >/dev/null || { printf 'sqlite3 is required.\n' >&2; exit 1; }
database=$1
[[ -f $database ]] || { printf 'Database does not exist: %s\n' "$database" >&2; exit 1; }
database=$(realpath -- "$database")
mkdir -p -- "$2"
output_directory=$(cd -- "$2" && pwd)
case "$output_directory" in
  *$'\n'*|*$'\r'*) printf 'Backup directory must not contain a newline.\n' >&2; exit 1 ;;
esac
staging_directory=$(mktemp -d "$output_directory/.rove-backup.XXXXXX")
trap 'rm -rf -- "$staging_directory"' EXIT
snapshot="$staging_directory/rove.db"
sqlite_destination=${snapshot//\\/\\\\}
sqlite_destination=${sqlite_destination//\"/\\\"}
sqlite3 -readonly "$database" '.timeout 1000' ".backup \"$sqlite_destination\""
schema=$(sqlite3 -readonly "$snapshot" 'PRAGMA user_version;')
[[ $schema =~ ^([1-9]|10)$ ]] || { printf 'Only schemas 1 through 10 are supported; snapshot schema is %s.\n' "$schema" >&2; exit 1; }
integrity=$(sqlite3 -readonly "$snapshot" 'PRAGMA quick_check;')
[[ $integrity == ok ]] || { printf 'Snapshot integrity check failed: %s\n' "$integrity" >&2; exit 1; }
artifact_count=0
if (( schema >= 4 )); then
  mkdir -m 700 -- "$staging_directory/artifacts"
  artifact_source="$(dirname -- "$database")/artifacts"
  while IFS='|' read -r artifact_id artifact_hash; do
    [[ $artifact_id =~ ^[a-fA-F0-9]{32}$ && $artifact_hash =~ ^[a-fA-F0-9]{64}$ ]] || { printf 'Invalid ready artifact metadata.\n' >&2; exit 1; }
    [[ -f $artifact_source/$artifact_id && ! -L $artifact_source/$artifact_id ]] || { printf 'Ready artifact missing or unsafe; retry backup: %s\n' "$artifact_id" >&2; exit 1; }
    cp -- "$artifact_source/$artifact_id" "$staging_directory/artifacts/$artifact_id"
    chmod 600 -- "$staging_directory/artifacts/$artifact_id"
    actual_hash=$(sha256sum "$staging_directory/artifacts/$artifact_id" | cut -d ' ' -f 1)
    [[ $actual_hash == "$artifact_hash" ]] || { printf 'Artifact digest mismatch: %s\n' "$artifact_id" >&2; exit 1; }
    artifact_count=$((artifact_count+1))
  done < <(sqlite3 -readonly -separator '|' "$snapshot" "SELECT id,sha256 FROM files WHERE state='ready' ORDER BY id;")
fi
{
  printf 'kind=rove-consistent-snapshot\nschema=%s\ncreated_utc=%s\n' "$schema" "$(date -u +%FT%TZ)"
  printf 'native_codex_rollouts_included=false\n'
  printf 'ready_artifacts_included=true\nartifact_count=%s\nincomplete_upload_bytes_included=false\ndedicated_credential_store_included=false\n' "$artifact_count"
  sqlite3 --version
} > "$staging_directory/backup-manifest.txt"
(
  cd -- "$staging_directory"
  sha256sum rove.db backup-manifest.txt > SHA256SUMS
  if (( artifact_count > 0 )); then sha256sum artifacts/* >> SHA256SUMS; fi
)
backup_name="backup-$(date -u +%Y%m%dT%H%M%SZ)-${staging_directory##*.}"
destination="$output_directory/$backup_name"
[[ ! -e $destination ]] || { printf 'Backup destination already exists.\n' >&2; exit 1; }
mv -- "$staging_directory" "$destination"
printf 'Consistent Rove backup: %s\n' "$destination"
