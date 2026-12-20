use super::{MAX_NATIVE_FRAME, RPC_TIMEOUT, write_native};
use futures_util::{SinkExt, StreamExt, stream::SplitSink};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, Command},
    sync::mpsc,
    time::timeout,
};
use tokio_tungstenite::{
    WebSocketStream,
    tungstenite::{Message, protocol::WebSocketConfig},
};

pub(super) enum NativeInput {
    Stdio(ChildStdin),
    #[cfg(unix)]
    Socket(SplitSink<WebSocketStream<tokio::net::UnixStream>, Message>),
}

impl NativeInput {
    pub async fn send(&mut self, value: &Value) -> Result<(), String> {
        let operation = async {
            match self {
                Self::Stdio(input) => {
                    let mut bytes = serde_json::to_vec(value).map_err(|error| error.to_string())?;
                    bytes.push(b'\n');
                    input
                        .write_all(&bytes)
                        .await
                        .map_err(|error| error.to_string())
                }
                #[cfg(unix)]
                Self::Socket(input) => input
                    .send(Message::Text(value.to_string().into()))
                    .await
                    .map_err(|error| error.to_string()),
            }
        };
        timeout(Duration::from_secs(5), operation)
            .await
            .map_err(|_| "Codex write timed out; delivery is uncertain".to_owned())?
    }
    pub async fn close(&mut self) {
        #[cfg(unix)]
        if let Self::Socket(input) = self {
            let _ = timeout(Duration::from_secs(2), input.close()).await;
        }
    }
}

pub(super) struct Connection {
    pub input: NativeInput,
    pub child: Option<Child>,
    pub receiver: mpsc::Receiver<Result<Value, String>>,
    pub shared: bool,
    pub version: String,
    pub epoch: String,
}

// Versions identify the peer. Protocol checks happen during initialization and discovery.
fn version_label(value: Option<&str>) -> &str {
    value
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.len() <= 96 && !s.contains(char::is_control))
        .unwrap_or("unknown")
}

fn managed_version(output: &str) -> &str {
    let mut parts = output.split_whitespace();
    match parts.next() {
        Some("codex-cli" | "codex") => version_label(parts.next()),
        _ => "unknown",
    }
}

#[cfg(unix)]
fn shared_version(report: &Value) -> anyhow::Result<&str> {
    let status = report["status"].as_str().unwrap_or("unknown");
    anyhow::ensure!(
        status == "running",
        "Existing Codex daemon is not running (status: {status}); no new engine was started"
    );
    Ok(version_label(report["appServerVersion"].as_str()))
}

fn check_initialize(response: &Value) -> anyhow::Result<()> {
    anyhow::ensure!(
        response["error"].is_null(),
        "Codex initialization: {}",
        response["error"]
    );
    anyhow::ensure!(
        response["result"]["userAgent"]
            .as_str()
            .is_some_and(|agent| !agent.trim().is_empty()),
        "Incompatible Codex initialize response: missing result.userAgent"
    );
    Ok(())
}

impl Connection {
    pub async fn open(root: &Path) -> anyhow::Result<Self> {
        let mode = std::env::var("ROVE_CODEX_MODE").unwrap_or_else(|_| "auto".into());
        anyhow::ensure!(
            matches!(mode.as_str(), "auto" | "shared" | "managed"),
            "ROVE_CODEX_MODE must be auto, shared or managed"
        );
        #[cfg(unix)]
        if mode != "managed" {
            let codex_home = codex_home()?;
            let socket = codex_home.join("app-server-control/app-server-control.sock");
            if socket.exists() {
                return Self::existing().await;
            }
            anyhow::ensure!(
                mode != "shared",
                "Existing Codex control socket not found; no new engine was started"
            );
        }
        let version = match timeout(
            Duration::from_secs(5),
            Command::new("codex")
                .arg("--version")
                .kill_on_drop(true)
                .output(),
        )
        .await
        {
            Ok(Ok(output)) if output.status.success() => {
                managed_version(&String::from_utf8_lossy(&output.stdout)).to_owned()
            }
            _ => "unknown".to_owned(),
        };
        let mut child = Command::new("codex")
            .args(["app-server", "--listen", "stdio://"])
            .current_dir(root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .kill_on_drop(true)
            .spawn()?;
        let input = child
            .stdin
            .take()
            .ok_or_else(|| anyhow::anyhow!("Codex stdin unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| anyhow::anyhow!("Codex stdout unavailable"))?;
        let (sender, receiver) = mpsc::channel(8);
        tokio::spawn(async move {
            let mut reader = BufReader::new(stdout);
            loop {
                let mut line = Vec::new();
                let result = match (&mut reader)
                    .take((MAX_NATIVE_FRAME + 1) as u64)
                    .read_until(b'\n', &mut line)
                    .await
                {
                    Ok(0) => Err("Codex app-server closed its output".into()),
                    Ok(_) if line.len() > MAX_NATIVE_FRAME => {
                        Err("Codex frame exceeds 2 MiB".into())
                    }
                    Ok(_) => serde_json::from_slice(&line)
                        .map_err(|error| format!("Invalid Codex JSON: {error}")),
                    Err(error) => Err(format!("Codex output: {error}")),
                };
                let failed = result.is_err();
                if sender.send(result).await.is_err() || failed {
                    break;
                }
            }
        });
        let mut connection = Self {
            input: NativeInput::Stdio(input),
            child: Some(child),
            receiver,
            shared: false,
            version,
            epoch: format!("managed-{}-{}", crate::now_ms(), std::process::id()),
        };
        connection.initialize().await?;
        eprintln!(
            "Codex: started managed app-server {} (stdio)",
            connection.version
        );
        Ok(connection)
    }

    pub async fn existing() -> anyhow::Result<Self> {
        #[cfg(unix)]
        {
            let home = codex_home()?;
            let output = timeout(
                Duration::from_secs(5),
                Command::new(home.join("packages/app-server-daemon/current/bin/codex"))
                    .args(["app-server", "daemon", "version"])
                    .kill_on_drop(true)
                    .output(),
            )
            .await??;
            anyhow::ensure!(
                output.status.success(),
                "Codex daemon version query failed ({})",
                output.status
            );
            let report: Value = serde_json::from_slice(&output.stdout)?;
            let version = shared_version(&report)?;
            let socket = home.join("app-server-control/app-server-control.sock");
            let connection = Self::shared(&socket, version).await?;
            eprintln!("Codex: connected to existing daemon {version} (shared)");
            Ok(connection)
        }
        #[cfg(not(unix))]
        anyhow::bail!("Shared Codex control sockets require Unix")
    }

    #[cfg(unix)]
    pub async fn shared(socket: &Path, version: &str) -> anyhow::Result<Self> {
        use std::os::unix::fs::MetadataExt;
        let identity = std::fs::metadata(socket)?;
        let stream = timeout(
            Duration::from_secs(5),
            tokio::net::UnixStream::connect(socket),
        )
        .await??;
        let config = WebSocketConfig::default()
            .max_message_size(Some(MAX_NATIVE_FRAME))
            .max_frame_size(Some(MAX_NATIVE_FRAME));
        let (socket, _) = timeout(
            Duration::from_secs(5),
            tokio_tungstenite::client_async_with_config("ws://localhost/", stream, Some(config)),
        )
        .await??;
        let (input, mut stream) = socket.split();
        let (sender, receiver) = mpsc::channel(8);
        tokio::spawn(async move {
            loop {
                let result = match stream.next().await {
                    Some(Ok(Message::Text(text))) => serde_json::from_str(&text)
                        .map_err(|error| format!("Invalid shared Codex JSON: {error}")),
                    Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                    Some(Ok(Message::Close(_))) | None => Err(
                        "Shared Codex connection closed; the external engine was left running"
                            .into(),
                    ),
                    Some(Ok(_)) => Err("Unexpected native WebSocket frame".into()),
                    Some(Err(error)) => Err(format!("Shared Codex connection: {error}")),
                };
                let failed = result.is_err();
                if sender.send(result).await.is_err() || failed {
                    break;
                }
            }
        });
        let mut connection = Self {
            input: NativeInput::Socket(input),
            child: None,
            receiver,
            shared: true,
            version: version.into(),
            epoch: format!("shared-{}-{}", identity.dev(), identity.ino()),
        };
        connection.initialize().await?;
        Ok(connection)
    }

    async fn initialize(&mut self) -> anyhow::Result<()> {
        write_native(&mut self.input, &json!({"id":"rove-init","method":"initialize","params":{"clientInfo":{"name":"rove","title":"Rove Web","version":"0.1.0"},"capabilities":{"experimentalApi":self.shared,"requiredHumanApproval":self.shared}}})).await.map_err(anyhow::Error::msg)?;
        timeout(RPC_TIMEOUT, async {
            loop {
                let response = self
                    .receiver
                    .recv()
                    .await
                    .ok_or_else(|| anyhow::anyhow!("Codex ended before initialization"))?
                    .map_err(anyhow::Error::msg)?;
                if response["id"] == "rove-init" {
                    break check_initialize(&response);
                }
                // No thread subscription or work is created during initialization.
            }
        })
        .await??;
        write_native(
            &mut self.input,
            &json!({"method":"initialized","params":{}}),
        )
        .await
        .map_err(anyhow::Error::msg)?;
        Ok(())
    }
}

#[cfg(unix)]
pub(super) fn codex_home() -> anyhow::Result<PathBuf> {
    std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|path| PathBuf::from(path).join(".codex")))
        .ok_or_else(|| anyhow::anyhow!("Cannot locate Codex home"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn managed_version_is_diagnostic_only() {
        assert_eq!(managed_version("codex-cli 0.175.0\n"), "0.175.0");
        assert_eq!(
            managed_version("codex-cli 0.181.2-alpha.3"),
            "0.181.2-alpha.3"
        );
        assert_eq!(managed_version("codex 1.0.0"), "1.0.0");
        assert_eq!(managed_version("unrecognized output"), "unknown");
    }

    #[test]
    fn initialization_requires_the_protocol_not_a_specific_release() {
        assert!(
            check_initialize(&json!({"result":{"userAgent":"codex/future","extra":true}})).is_ok()
        );
        assert!(check_initialize(&json!({"result":{}})).is_err());
        assert!(check_initialize(&json!({"result":{"userAgent":""}})).is_err());
        assert!(check_initialize(&json!({"error":{"message":"unsupported"}})).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn shared_version_uses_the_running_server_not_the_cli() {
        for version in ["0.177.1", "0.177.4", "0.178.0", "1.1.0-beta.1"] {
            let report =
                json!({"status":"running","cliVersion":"0.175.0","appServerVersion":version});
            assert_eq!(shared_version(&report).unwrap(), version);
        }
        assert_eq!(
            shared_version(&json!({"status":"running","cliVersion":"0.177.4"})).unwrap(),
            "unknown"
        );
        assert!(shared_version(&json!({"status":"stopped","appServerVersion":"0.177.4"})).is_err());
    }
}
