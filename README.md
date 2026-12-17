<p align="center"><img src="design/assets/rove-icon.png" alt="Rove" width="88"></p>
<h1 align="center">Rove</h1>
<p align="center"><strong>English</strong> · <a href="README.zh-CN.md">简体中文</a></p>
<p align="center">Run CLI agents on your computer. Review changes and reply from your phone.</p>
<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="docs/build.md">Build the client</a> ·
  <a href="CONTRIBUTING.md">Contribute</a> ·
  <a href="LICENSE">MIT</a>
</p>

You step away from your desk and Codex pauses to ask a question. Open Rove on your phone to see which files changed and what Codex needs. Read the diff, send a reply, and the same task continues on your computer.

Rove is a self-hosted client for CLI agents. A service on your computer connects to your local agents. Your phone talks to that service over HTTPS and WebSocket. Your repositories, tools, and model credentials stay on your computer, so you don't need a separate API key on your phone. Keep the computer on and reachable.

## Review a change on your phone

| Pick a workspace session | Inspect the diff | Check the regression test results |
| :---: | :---: | :---: |
| [![Session list](docs/screenshots/sessions.jpg)](docs/screenshots/sessions.jpg) | [![Line-by-line diff of the pagination component](docs/screenshots/diff.jpg)](docs/screenshots/diff.jpg) | [![Test results in a table and code block](docs/screenshots/chat.jpg)](docs/screenshots/chat.jpg) |

These screenshots come from a HarmonyOS device running with isolated sample data. The example fixes a pagination bug that showed `1 / 0` when a search returned no results. Expand a file to see the changes. As you scroll back, new output stays below your reading position. Tap **Latest output** (最新输出) to jump back to the bottom.

## What you can do

- **Pick up a task.** Browse active, past, and archived sessions or start a task in a workspace. In shared mode, you can follow an existing Codex run. Model selection, reasoning effort, Plan, and Goal depend on the connected CLI.
- **Review requests.** Read Markdown, code, images, and diffs. Send messages and attachments, answer questions, and approve or deny requests. A stale notification can't authorize an expired request.
- **Stay in the conversation.** Load earlier messages without losing your draft. Type `/` to see which commands the session supports. When shared Codex is idle, use `/compact` to shorten the context. On mobile, you can also [dictate messages or hear replies read aloud](docs/build.md#语音输入).
- **Catch up away from chat.** Open **Pending** (待处理) to read summaries, mark items as read, or clear the history. Rove supports HarmonyOS Push Kit, Windows desktop alerts, and online alerts on Android and in browsers. You can [mute notification sounds](docs/build.md#通知) and keep the alerts visible.
- **Work with other CLIs.** Local hooks can report activity from Claude Code and Grok. Use tmux to view or control a live terminal. Reading a transcript, resuming from history, and attaching to a running terminal are separate operations.

## Quick start

Download the server and mobile packages for your devices from [GitHub Releases](https://github.com/noahlann/rove/releases/latest). The server includes a web client. With a prebuilt package, you need Node.js 22.12+ and a configured Codex CLI. You can skip installing Rust and Flutter.

### Install the desktop service

For Linux x64 or ARM64 archives containing `rove`, open the extracted directory as your usual Codex user. This requires a working `systemctl --user`. Substitute your project directory and your HTTPS origin from step 2.

```bash
./rove install --workspace "/absolute/path/to/project" --origin https://rove.example.com --name "Studio"
export PATH="$HOME/.local/bin:$PATH"
rove status
rove pair
```

All install flags are optional. The service waits for shared Codex by default. Start Codex on the computer and check for `shared_codex` and `history=true` in `rove status`. Each computer needs its own reachable HTTPS origin for pairing. Run `rove pair` for read-only access or `rove pair --control` for interactive access. Each QR code works once and expires after five minutes.

Use `rove config` to inspect settings. Edit `~/.config/rove/desktop.env` ([example](config/service.env.example)), then run `rove restart`. An empty workspace setting uses a dedicated empty directory. Push Kit reads `~/.config/rove/push.env`. Run `rove start`, `rove stop` or `rove logs` as needed. Remove any hooks you installed before running `rove uninstall`. Configuration, pairings and the database in `~/.local/share/rove/desktop` survive removal.

The systemd user manager starts the service. WSL requires systemd. Installation leaves Windows startup and WSL lifetime unchanged. Existing custom units are preserved. The foreground launcher uses a separate database under `.rove/emulator`. Stop the previous instance before switching and pair again for a new database.

### Update the server

Linux and WSL services installed with `rove install` can update from GitHub Releases using GNU tar and `flock`. If your CLI predates `update`, run `./rove install` once from a package with update support. This restarts the service.

```bash
rove update --check       # Compare installed and latest stable versions
rove update               # Verify and install the update
rove auto-update on       # Enable daily updates (off by default)
rove auto-update status   # Show timer state and next run
rove auto-update off      # Disable daily updates
```

Updates briefly disconnect clients and preserve configuration, pairings and data. Rove defers updates while shared Codex is busy, has pending requests or loses its connection. The timer retries on its next run and skips stopped services. In `managed` or `auto` mode, wait for tasks to finish, then run `rove stop`, `rove update` and `rove start` in order. Inspect automatic updates with `journalctl --user -u rove-update.service`.

### 1. Start in the foreground

Skip this step if you installed the service. These commands also work with older archives.

Use Linux or Windows with WSL 2. Sign in to the Codex CLI and make sure it supports `codex app-server`. Run the following commands on Linux or inside WSL.

**With a prebuilt server**, extract the archive, open its directory, and replace the example path with the absolute path to an existing project.

```bash
export ROVE_WORKSPACE_ROOT=/absolute/path/to/project
scripts/rove-desktop start --no-push
```

**To build from source**, install Git, a C build toolchain, and Rust via rustup so it picks up the repository's pinned version. These commands use Rove's own repository as the first workspace.

```bash
git clone https://github.com/noahlann/rove.git
cd rove
cargo build --locked -p rove-daemon
export ROVE_WORKSPACE_ROOT="$PWD"
scripts/rove-desktop start --no-push
```

In another terminal, run `curl -fsS http://127.0.0.1:19527/health`. The response should show `rove` in the `service` field.

By default, Rove looks for an existing Codex control socket. If it can't find one, it starts a managed app-server. To connect only to an existing shared server, set `ROVE_CODEX_MODE=shared` before starting Rove. Startup will fail with an error if no shared server is available.

### 2. Connect your phone

Set up an HTTPS address your phone can reach. Use your own reverse proxy or tunnel to forward requests to `127.0.0.1:19527` on your computer. Preserve the WebSocket upgrade and authentication headers. Rove doesn't provide a public relay. Keep the local HTTP port off the public internet.

For the installed service, set the origin and run `rove pair`. The following instructions apply to the foreground launcher. Type `quit` in the service console. Replace the example domain with your own and restart the service.

```bash
export ROVE_PUBLIC_ORIGIN=https://rove.example.com
scripts/rove-desktop start --no-push
```

You can also create a local `.rove/desktop.env` using the [example configuration](config/desktop.env.example). Environment variables take precedence. On Windows, run `scripts\Rove.cmd` to start the service in WSL.

1. Type `qr` in the service console for a read-only invitation. Type `control` if you need to send messages, operate a terminal, or approve requests.
2. In the [HarmonyOS client](docs/build.md#harmonyos-next), choose **Scan to pair** (扫码配对). Check the address and permissions before confirming. Each QR code works once and expires after five minutes.
3. Open **Sessions** (会话). To add another project, type `workspace /absolute/path/to/project` in the service console and refresh the workspace list on your phone.

Grant control only to devices you trust. Treat each QR code as a short-lived credential and keep it out of issue reports and screen recordings.

#### Connect multiple phones and computers

Since v1.0.2, one phone can connect to several computers at once, and each computer can pair with several phones.

Run Rove separately on each computer and generate a fresh invitation for each pairing. On your phone, tap the computer name in the upper left, choose **Add computer** (添加电脑), scan the code or enter the pairing token, and select **Save connection securely** (安全保存连接). Search by note, address, or short code. You can reorder connections, set a default, or remove a computer.

Neither side sets a fixed limit on pairings. Capacity depends on secure storage, memory, and network resources. You can revoke one pairing without disconnecting other devices. Clients connected to the same computer share session state, approvals, and notification read status.

Choose **All computers** (全部电脑) to see sessions, history, requests, and notifications in chronological order. Actions in an existing session go to the computer that owns it. When starting a session or reattaching to a terminal, choose the computer first. If one goes offline, the other connections keep working.

For HarmonyOS background notifications, [configure Push Kit on each computer](docs/build.md#通知). Switching computers leaves push notifications from the others enabled. Android currently receives alerts only while online. The web client connects only to the current site.

### 3. Connect other CLIs (optional)

```bash
scripts/rove-desktop hooks status
scripts/rove-desktop hooks install claude
scripts/rove-desktop cli claude
```

Terminal access requires tmux. You can replace `claude` with `grok` or `codex`. Installing a notification hook backs up the current user's CLI configuration. Restart the CLI and follow its prompts to enable the hook. To remove it, run `scripts/rove-desktop hooks remove claude`. Hooks cannot approve requests automatically or move a standalone terminal into tmux.

## Builds and platforms

| Platform | Current status |
| --- | --- |
| HarmonyOS NEXT | Releases include unsigned HAPs for ARM64 devices and the x64 emulator. Sign the package before installation. Pairing, sessions, diffs, incremental output, and landscape image zoom have been tested on a physical device with a debug-signed build. Push Kit requires your own app identity and service account. |
| Android | ARM64 APK for Android 7.0 and later. The release build and signature have been verified. **No physical Android device testing yet.** Use manual pairing. |
| iOS | **No iOS host, build, or device testing yet.** |
| Web | The desktop service includes a lightweight web interface. Build Flutter Web separately to serve it at `/client/`. |
| Windows | Runs the service through WSL and supports desktop notifications. There is no native Windows execution backend. |

```bash
# Run from the repository root with the relevant SDK installed.
bash scripts/assemble-ohos.sh arm64   # Build HarmonyOS AOT and Rust libraries, then package and sign in DevEco
bash scripts/build-android.sh         # Build an Android ARM64 debug APK
```

See the [build guide](docs/build.md) (in Chinese) for toolchain versions, signing, push configuration, and build instructions.

## Tech stack

| Component | Implementation |
| --- | --- |
| [Desktop service](crates/rove-daemon) | Rust, Tokio, and Axum expose sessions, requests, files, and terminals over REST and WebSocket. |
| [Storage](crates/rove-store) | SQLite stores session state, command receipts, and notification records. |
| [Session sync](crates/rove-core) · [Client bindings](crates/rove-ffi) | Rust handles event ordering and state updates. Mobile clients use the C ABI and browsers use WebAssembly. |
| [Client](apps/mobile) | Flutter and Dart power the UI. ArkTS and Kotlin handle system notifications, credential storage, and file selection. |

## Contributing

[Open an issue](https://github.com/noahlann/rove/issues) or submit a pull request. For session sync problems, include your CLI version, how you connected, and whether the problem appeared on your computer or phone. Keep raw transcripts, connection secrets, and screenshots with personal information out of reports. See the [contributing guide](CONTRIBUTING.md) for reproduction steps and testing conventions.

## License

Rove is available under the [MIT License](LICENSE). Bundled [fonts](apps/mobile/assets/fonts/README.md) and [web dependencies](apps/web/vendor/README.md) retain their own licenses.
