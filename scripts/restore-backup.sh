#!/usr/bin/env bash
set -euo pipefail
umask 077
if [[ $# -ne 2 || ${1:-} == --help ]]; then
  printf 'Usage: bash scripts/restore-backup.sh BACKUP_DIRECTORY NEW_DATA_DIRECTORY\nRestores a verified snapshot to a new directory. Never overwrites a running database.\n'
  if [[ ${1:-} == --help ]]; then exit 0; else exit 1; fi
fi
command -v sqlite3 >/dev/null || { printf 'sqlite3 is required.\n' >&2; exit 1; }
source_directory=$(realpath -- "$1")
destination=$2
[[ -d $source_directory && -f $source_directory/rove.db && -f $source_directory/SHA256SUMS ]] || { printf 'Backup files missing.\n' >&2; exit 1; }
[[ ! -e $destination ]] || { printf 'Restore destination must not exist.\n' >&2; exit 1; }
(
  cd -- "$source_directory"
  sha256sum --check SHA256SUMS
)
schema=$(sqlite3 -readonly "$source_directory/rove.db" 'PRAGMA user_version;')
[[ $schema =~ ^([1-9]|10)$ ]] || { printf 'Unsupported backup schema: %s\n' "$schema" >&2; exit 1; }
[[ $(sqlite3 -readonly "$source_directory/rove.db" 'PRAGMA quick_check;') == ok ]] || { printf 'Database integrity failed.\n' >&2; exit 1; }
mkdir -m 700 -- "$destination"
install -m 600 -- "$source_directory/rove.db" "$destination/rove.db"
if (( schema >= 4 )); then
  mkdir -m 700 -- "$destination/artifacts"
  while IFS= read -r artifact_id; do
    [[ $artifact_id =~ ^[a-fA-F0-9]{32}$ && -f $source_directory/artifacts/$artifact_id && ! -L $source_directory/artifacts/$artifact_id ]] || { printf 'Invalid artifact: %s\n' "$artifact_id" >&2; exit 1; }
    install -m 600 -- "$source_directory/artifacts/$artifact_id" "$destination/artifacts/$artifact_id"
  done < <(sqlite3 -readonly "$destination/rove.db" "SELECT id FROM files WHERE state='ready' ORDER BY id;")
  sqlite3 "$destination/rove.db" "UPDATE files SET state='expired' WHERE state='uploading';"
fi
printf 'Restored to %s. Native Agent processes, credentials and incomplete upload bytes were not restored.\n' "$destination"
