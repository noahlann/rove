# Rove server and Web package

Linux GNU daemon with embedded Web assets, Codex shared/managed adapters, device
pairing, artifacts, native tmux terminal profiles, local Hook observations, audit,
diagnostics and optional notification webhook delivery. This is a local preview;
mobile hosts and signed cross-platform installers are not included.

An optional compiled Flutter client is included when `flutter_client_sha256` in
`build-manifest.txt` is not `not_included`. Keep `client/` beside the daemon and
open `/client/` on the same origin. `ROVE_CLIENT_DIR` can select another verified
immutable client directory. Flutter assets, CanvasKit, fonts and Rust WASM are
local; this is a Web release, not a signed HAP or APK.

Verify the archive against a trusted checksum, then run
`sha256sum --check SHA256SUMS` inside the extracted directory. Checksums detect
changes; they do not establish publisher identity. xterm.js 5.5.0 is bundled under
the MIT license in `XTERM-LICENSE`.

Run `./rove-daemon --help`. Use a private `ROVE_TOKEN` of at least 16 bytes, an
existing `ROVE_WORKSPACE_ROOT`, a private data directory and `--codex`.
`ROVE_CODEX_MODE=shared` connects only to the supported existing Codex engine;
it never launches a replacement engine. `managed` explicitly starts a separate
owned engine. Neither mode restores a native execution from a SQLite backup.

The user-service template runs `--codex` with private configuration at
`~/.config/rove/daemon.env` and data under `~/.local/share/rove`. Set the workspace
and token before enabling it. `ROVE_TERMINAL_PATH` can supply CLI executable paths
missing from the service manager's PATH. tmux is required for terminal profiles.
Standalone terminals need a shareable native endpoint; reading a transcript does
not attach to its process.

`tools/backup-foundation.sh DATABASE OUTPUT_DIRECTORY` supports schemas 1–8,
uses SQLite online backup and copies ready immutable artifacts with digest
verification. Concurrent deletion aborts the backup for retry. External native
rollouts, credentials and incomplete upload bytes are excluded.
`tools/restore-backup.sh BACKUP_DIRECTORY NEW_DATA_DIRECTORY` verifies checksums
and restores into a new directory, never over an active database. Incomplete
uploads become expired. Point a stopped/new daemon at the restored database;
unknown commands are not automatically replayed. Keep the matching binary and
pre-upgrade backup for rollback; schemas are never automatically downgraded.

`tools/rove-hook.mjs claude` consumes native Hook JSON through `ROVE_HOOK_SOCKET`.
It always exits without a permission decision, with a 200 ms deadline. Hook mode
is read-only observation, independent of native terminal control.
Optional webhook configuration is a private 0600 JSON file selected by
`ROVE_NOTIFICATION_CONFIG`; provider acceptance does not prove device delivery.
No endpoint or notification credentials are bundled or enabled by default.
