use crate::{ApiError, AppState, StoreHandle, identity::Principal, now_ms};
use axum::{
    Extension, Json,
    extract::{
        Path, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::{HeaderMap, StatusCode},
    response::Response,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{collections::HashMap, path::PathBuf, process::Stdio, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::{ChildStdin, Command},
    sync::{Mutex, broadcast, oneshot, watch},
    time::{Instant, timeout},
};

type Frame = Arc<str>;
type Snapshot = Result<(Value, broadcast::Receiver<Frame>), ApiError>;
#[derive(Clone)]
pub(crate) struct Terminals {
    root: Arc<PathBuf>,
    store: StoreHandle,
    handles: Arc<Mutex<HashMap<String, Handle>>>,
    create_gate: Arc<Mutex<()>>,
}
#[derive(Clone)]
struct Handle {
    state: Arc<Mutex<TermState>>,
    input: Arc<Mutex<ChildStdin>>,
    gate: Arc<Mutex<()>>,
    cancel: watch::Sender<bool>,
    socket: Option<PathBuf>,
    pane: String,
}
struct TermState {
    epoch: String,
    seq: u64,
    updates: broadcast::Sender<Frame>,
    capture: Option<Capture>,
    lease: Option<Lease>,
    generation: u64,
    size_version: u64,
    closed: bool,
}
struct Capture {
    key: Option<String>,
    bytes: Vec<u8>,
    overflow: bool,
    geometry: [u16; 4],
    reply: oneshot::Sender<Snapshot>,
}
struct Lease {
    hash: String,
    owner: String,
    client: String,
    expires: Instant,
    sequence: u64,
}
fn error(status: StatusCode, code: &'static str, message: impl Into<String>) -> ApiError {
    ApiError::new(status, code, message)
}
fn conflict(message: impl Into<String>) -> ApiError {
    error(StatusCode::CONFLICT, "terminal_conflict", message)
}
fn actor_id(principal: &Principal) -> String {
    principal
        .id
        .clone()
        .unwrap_or_else(|| "administrator".into())
}
fn pane_id(value: &str) -> bool {
    value.starts_with('%')
        && value.len() <= 16
        && value[1..].bytes().all(|b| b.is_ascii_digit())
        && value.len() > 1
}
pub(crate) fn codex_tui_installed() -> bool {
    cfg!(unix) && executable("tmux").is_some() && executable("codex").is_some()
}

fn executable(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("ROVE_TERMINAL_PATH").or_else(|| std::env::var_os("PATH"))?;
    std::env::split_paths(&path)
        .map(|path| path.join(name))
        .find(|path| {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                path.metadata()
                    .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
            }
            #[cfg(not(unix))]
            {
                path.is_file()
            }
        })
}
const IDENTITY: &str = "#{pane_id}@#{pane_pid}@#{pid}@#{start_time}";
fn native_identity(value: &str) -> bool {
    let fields = value.split('@').collect::<Vec<_>>();
    fields.len() == 4
        && pane_id(fields[0])
        && fields[1..].iter().all(|part| {
            !part.is_empty() && part.len() <= 20 && part.bytes().all(|b| b.is_ascii_digit())
        })
}
fn command(socket: Option<&PathBuf>) -> Command {
    let mut cmd = Command::new("tmux");
    if let Some(socket) = socket {
        cmd.arg("-S").arg(socket);
    }
    cmd.env_remove("ROVE_TOKEN").kill_on_drop(true);
    if let Some(path) = std::env::var_os("ROVE_TERMINAL_PATH") {
        cmd.env("PATH", path);
    }
    cmd
}
async fn native(socket: Option<&PathBuf>, args: Vec<String>) -> Result<Vec<u8>, ApiError> {
    let mut child = command(socket)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| {
            error(
                StatusCode::SERVICE_UNAVAILABLE,
                "tmux_unavailable",
                e.to_string(),
            )
        })?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| conflict("Missing tmux stdout"))?;
    let stderr = child
        .stderr
        .take()
        .ok_or_else(|| conflict("Missing tmux stderr"))?;
    timeout(Duration::from_secs(5), async {
        let mut output = Vec::new();
        let mut diagnostic = Vec::new();
        let mut stdout = stdout.take(262145);
        let mut stderr = stderr.take(16385);
        let (out, err) = tokio::join!(
            stdout.read_to_end(&mut output),
            stderr.read_to_end(&mut diagnostic)
        );
        out.map_err(|e| conflict(e.to_string()))?;
        err.map_err(|e| conflict(e.to_string()))?;
        if output.len() > 262144 || diagnostic.len() > 16384 {
            let _ = child.kill().await;
            return Err(error(
                StatusCode::PAYLOAD_TOO_LARGE,
                "terminal_payload",
                "tmux response exceeded its byte budget",
            ));
        }
        let status = child.wait().await.map_err(|e| conflict(e.to_string()))?;
        if !status.success() {
            return Err(conflict(String::from_utf8_lossy(&diagnostic)));
        }
        Ok(output)
    })
    .await
    .map_err(|_| {
        error(
            StatusCode::GATEWAY_TIMEOUT,
            "terminal_timeout",
            "tmux outcome is unknown; do not replay terminal input",
        )
    })?
}
fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).into()).collect()
}
fn decode(bytes: &[u8]) -> Vec<u8> {
    let mut result = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\'
            && i + 3 < bytes.len()
            && bytes[i + 1..i + 4]
                .iter()
                .all(|b| (b'0'..=b'7').contains(b))
        {
            result.push(
                ((bytes[i + 1] - b'0') as u16 * 64
                    + (bytes[i + 2] - b'0') as u16 * 8
                    + (bytes[i + 3] - b'0') as u16) as u8,
            );
            i += 4;
        } else {
            result.push(bytes[i]);
            i += 1;
        }
    }
    result
}
impl TermState {
    fn emit(&mut self, value: Value) {
        let _ = self.updates.send(Arc::from(value.to_string()));
    }
    fn lease_value(&self) -> Value {
        json!({"epoch":self.epoch,"generation":self.generation,"input_sequence":self.lease.as_ref().map(|lease|lease.sequence).unwrap_or(0),"size_version":self.size_version,"owner":self.lease.as_ref().filter(|lease|lease.expires>Instant::now()).map(|lease|&lease.client),"expires_in_ms":self.lease.as_ref().map(|lease|lease.expires.saturating_duration_since(Instant::now()).as_millis()as u64).unwrap_or(0)})
    }
    fn check(&self, principal: &Principal, input: &Operation) -> Result<(), ApiError> {
        let valid = self.lease.as_ref().is_some_and(|lease| {
            lease.expires > Instant::now()
                && lease.owner == actor_id(principal)
                && lease.client == input.client_id
                && lease.hash == crate::identity::hash(&input.lease_token)
        });
        if !valid || input.generation != self.generation {
            return Err(conflict(
                "Acquire the current input lease before controlling this terminal",
            ));
        }
        Ok(())
    }
}
impl Terminals {
    pub fn new(store: StoreHandle) -> Self {
        Self {
            root: store.root.clone(),
            store,
            handles: Arc::new(Mutex::new(HashMap::new())),
            create_gate: Arc::new(Mutex::new(())),
        }
    }
    fn own_socket(&self) -> PathBuf {
        self.root.join("terminal.sock")
    }
    async fn ensure_server(&self) -> Result<(), ApiError> {
        if std::env::var_os("INVOCATION_ID").is_none() {
            return Ok(());
        }
        let socket = self.own_socket();
        if native(Some(&socket), args(&["display-message", "-p", "#{pid}"]))
            .await
            .is_ok()
        {
            return Ok(());
        }
        // A daemon's service cgroup is stopped as a unit. Give persistent native
        // terminals their own owner so restarting Rove cannot kill their PTYs.
        let unit = format!(
            "rove-terminals-{}",
            &crate::identity::hash(&socket.to_string_lossy())[..16]
        );
        let tmux = executable("tmux").ok_or_else(|| conflict("tmux is not installed"))?;
        let output = timeout(
            Duration::from_secs(5),
            Command::new("systemd-run")
                .args([
                    "--user",
                    "--quiet",
                    "--collect",
                    "--property=Type=exec",
                    "--property=UMask=0077",
                    "--unit",
                    &unit,
                    "--",
                ])
                .arg(tmux)
                .arg("-D")
                .arg("-S")
                .arg(&socket)
                .env_remove("ROVE_TOKEN")
                .kill_on_drop(true)
                .output(),
        )
        .await
        .map_err(|_| conflict("Timed out starting the native terminal owner"))?
        .map_err(|e| conflict(e.to_string()))?;
        if !output.status.success() {
            return Err(conflict(format!(
                "Could not start an independent terminal owner: {}",
                String::from_utf8_lossy(&output.stderr)
            )));
        }
        for _ in 0..40 {
            if native(Some(&socket), args(&["display-message", "-p", "#{pid}"]))
                .await
                .is_ok()
            {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        Err(conflict("Native terminal owner did not become ready"))
    }
    fn target(&self, id: &str) -> Result<(Option<PathBuf>, String), ApiError> {
        let (scope, identity) = id
            .split_once(':')
            .ok_or_else(|| conflict("Invalid terminal identity"))?;
        if !native_identity(identity) || !matches!(scope, "own" | "local") {
            return Err(conflict("Invalid terminal identity"));
        }
        Ok((
            if scope == "own" {
                Some(self.own_socket())
            } else {
                None
            },
            identity.split('@').next().unwrap_or_default().into(),
        ))
    }
    async fn get(&self, id: &str) -> Result<Handle, ApiError> {
        let mut handles = self.handles.lock().await;
        handles.retain(|_, handle| {
            handle
                .state
                .try_lock()
                .map(|state| !state.closed)
                .unwrap_or(true)
        });
        if let Some(handle) = handles.get(id) {
            if !handle.state.lock().await.closed {
                return Ok(handle.clone());
            }
            handles.remove(id);
        }
        if handles.len() >= 8 {
            return Err(error(
                StatusCode::SERVICE_UNAVAILABLE,
                "terminal_budget",
                "At most eight native terminals may be observed",
            ));
        }
        let (socket, pane) = self.target(id)?;
        let actual = native(
            socket.as_ref(),
            args(&["display-message", "-p", "-t", &pane, IDENTITY]),
        )
        .await?;
        if String::from_utf8_lossy(&actual).trim()
            != id
                .split_once(':')
                .map(|(_, value)| value)
                .unwrap_or_default()
        {
            return Err(conflict(
                "The native terminal identity changed; refresh the terminal list",
            ));
        }
        let mut child = command(socket.as_ref())
            .args([
                "-C",
                "attach-session",
                "-f",
                "ignore-size",
                "-r",
                "-t",
                &pane,
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|e| conflict(e.to_string()))?;
        let input = child
            .stdin
            .take()
            .ok_or_else(|| conflict("Missing control stdin"))?;
        let output = child
            .stdout
            .take()
            .ok_or_else(|| conflict("Missing control stdout"))?;
        let state = Arc::new(Mutex::new(TermState {
            epoch: crate::identity::secret(16)?,
            seq: 0,
            updates: broadcast::channel(64).0,
            capture: None,
            lease: None,
            generation: 0,
            size_version: 0,
            closed: false,
        }));
        let (cancel, mut cancelled) = watch::channel(false);
        let handle = Handle {
            state: state.clone(),
            input: Arc::new(Mutex::new(input)),
            gate: Arc::new(Mutex::new(())),
            cancel,
            socket,
            pane: pane.clone(),
        };
        let mut shutdown = self.store.shutdown.subscribe();
        let store = self.store.clone();
        let terminal = id.to_owned();
        tokio::spawn(async move {
            let mut reader = BufReader::new(output);
            let mut line = Vec::new();
            let mut idle = tokio::time::interval(Duration::from_secs(10));
            let mut idle_ticks = 0;
            loop {
                line.clear();
                let mut limited = (&mut reader).take(1048577);
                let result = tokio::select! {
                    _=idle.tick()=>{let state=state.lock().await;if state.updates.receiver_count()==0 && state.capture.is_none() && !state.lease.as_ref().is_some_and(|lease|lease.expires>Instant::now()){idle_ticks+=1;}else{idle_ticks=0;}if idle_ticks>=3{break;}continue;},
                    _ = cancelled.changed()=>break,_=shutdown.changed()=>break,result=limited.read_until(b'\n',&mut line)=>result
                };
                if result.ok().is_none_or(|n| n == 0) || line.len() > 1048576 {
                    break;
                }
                if line.last() == Some(&b'\n') {
                    line.pop();
                }
                let text = String::from_utf8_lossy(&line);
                let mut state = state.lock().await;
                if let Some(capture) = state.capture.as_mut() {
                    if capture.key.is_none() && text.starts_with("%begin ") && text.ends_with(" 1")
                    {
                        capture.key = Some(text[7..].to_owned());
                        continue;
                    }
                    if let Some(key) = capture.key.as_ref() {
                        if text == format!("%end {key}") || text == format!("%error {key}") {
                            let capture = state
                                .capture
                                .take()
                                .expect("capture exists while holding state lock");
                            if capture.overflow || text.starts_with("%error") {
                                let _ = capture.reply.send(Err(conflict(
                                    "Could not capture a bounded native terminal screen",
                                )));
                            } else {
                                let mut bytes = capture.bytes;
                                if bytes.ends_with(b"\r\n") {
                                    bytes.truncate(bytes.len() - 2);
                                }
                                bytes.extend_from_slice(
                                    format!(
                                        "\x1b[{};{}H",
                                        capture.geometry[3] + 1,
                                        capture.geometry[2] + 1
                                    )
                                    .as_bytes(),
                                );
                                let snapshot = json!({"type":"terminal_snapshot","epoch":state.epoch,"cursor":state.seq.to_string(),"cols":capture.geometry[0],"rows":capture.geometry[1],"data":STANDARD.encode(bytes),"lease":state.lease_value()});
                                let receiver = state.updates.subscribe();
                                let _ = capture.reply.send(Ok((snapshot, receiver)));
                            }
                            continue;
                        }
                        if capture.bytes.len() + line.len() < 262144 {
                            capture.bytes.extend_from_slice(&line);
                            capture.bytes.extend_from_slice(b"\r\n");
                        } else {
                            capture.overflow = true;
                        }
                        continue;
                    }
                }
                let prefix = format!("%output {pane} ");
                if let Some(data) = line.strip_prefix(prefix.as_bytes()) {
                    for chunk in decode(data).chunks(8192) {
                        state.seq += 1;
                        let value = json!({"type":"terminal_output","epoch":state.epoch,"cursor":state.seq.to_string(),"data":STANDARD.encode(chunk)});
                        state.emit(value);
                    }
                } else if text.starts_with("%exit") {
                    break;
                }
            }
            let mut state = state.lock().await;
            state.closed = true;
            state.lease = None;
            state.emit(json!({"type":"terminal_disconnected","message":"The observer detached; native execution ownership did not change"}));
            if let Some(capture) = state.capture.take() {
                let _ = capture
                    .reply
                    .send(Err(conflict("Native terminal observer disconnected")));
            }
            drop(state);
            let _ = child.kill().await;
            let _ = store
                .run(move |store| store.audit("daemon", "DETACH", &terminal, 200, None, now_ms()))
                .await;
        });
        handles.insert(id.into(), handle.clone());
        Ok(handle)
    }
    async fn snapshot(&self, id: &str) -> Snapshot {
        let handle = self.get(id).await?;
        let _gate = handle.gate.lock().await;
        let geometry = native(
            handle.socket.as_ref(),
            args(&[
                "display-message",
                "-p",
                "-t",
                &handle.pane,
                "#{pane_width} #{pane_height} #{cursor_x} #{cursor_y}",
            ]),
        )
        .await?;
        let values = String::from_utf8_lossy(&geometry)
            .split_whitespace()
            .map(str::parse::<u16>)
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| conflict("Invalid native terminal geometry"))?;
        if values.len() != 4
            || !(1..=1000).contains(&values[0])
            || !(1..=300).contains(&values[1])
            || values[2] >= values[0]
            || values[3] >= values[1]
        {
            return Err(conflict("Terminal geometry exceeds the bounded viewer"));
        }
        let geometry = [values[0], values[1], values[2], values[3]];
        let (reply, receiver) = oneshot::channel();
        {
            let mut state = handle.state.lock().await;
            if state.capture.is_some() {
                return Err(error(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "terminal_busy",
                    "Another terminal snapshot is being captured",
                ));
            }
            state.capture = Some(Capture {
                key: None,
                bytes: Vec::new(),
                overflow: false,
                geometry,
                reply,
            });
        }
        let request = format!("capture-pane -p -e -t {} -S -100\n", handle.pane);
        if timeout(
            Duration::from_secs(5),
            handle.input.lock().await.write_all(request.as_bytes()),
        )
        .await
        .map_or(true, |result| result.is_err())
        {
            handle.cancel.send_replace(true);
            return Err(conflict("Could not request a native terminal snapshot"));
        }
        timeout(Duration::from_secs(5), receiver)
            .await
            .map_err(|_| {
                handle.cancel.send_replace(true);
                conflict("Native terminal snapshot timed out")
            })?
            .map_err(|_| conflict("Native terminal observer disconnected"))?
    }
}
pub(crate) async fn list(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let mut items = Vec::new();
    let mut diagnostics = Vec::new();
    for (scope, socket) in [("own", Some(state.terminals.own_socket())), ("local", None)] {
        match native(socket.as_ref(),args(&["list-panes","-a","-F","#{pane_id}@#{pane_pid}@#{pid}@#{start_time}\t#{session_name}\t#{pane_current_command}\t#{pane_current_path}\t#{pane_dead}"])).await{
            Ok(output)=>for line in String::from_utf8_lossy(&output).lines().take(32){let fields=line.splitn(5,'\t').collect::<Vec<_>>();if fields.len()==5&&native_identity(fields[0]){items.push(json!({"id":format!("{scope}:{}",fields[0]),"name":fields[1],"command":fields[2],"workspace":fields[3],"exited":fields[4]=="1","mode":"tmux","live_attach":true,"structured_approval":false,"managed":scope=="own"}));}},
            Err(error)=>diagnostics.push(json!({"scope":scope,"message":error.to_string()})),
        }
    }
    let profiles=[("shell","/bin/bash"),("claude","claude"),("grok","grok"),("gemini","gemini"),("codex","codex")].into_iter().map(|(id,binary)|json!({"id":id,"installed":if binary.starts_with('/') {std::path::Path::new(binary).is_file()}else{executable(binary).is_some()},"mode":"native_terminal","resume":matches!(id,"claude"|"grok"),"background_attach":id=="claude"})).collect::<Vec<_>>();
    Ok(Json(
        json!({"items":items,"profiles":profiles,"diagnostics":diagnostics,"capabilities":{"terminal":executable("tmux").is_some(),"input_lease":true,"structured_approval":false},"records":state.store.run(|store|store.terminals()).await?}),
    ))
}
pub(crate) async fn forget(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let (socket, pane) = state.terminals.target(&id)?;
    if !id.starts_with("own:") {
        return Err(conflict(
            "Only managed terminal registration can be removed",
        ));
    }
    if let Ok(actual) = native(
        socket.as_ref(),
        args(&["display-message", "-p", "-t", &pane, IDENTITY]),
    )
    .await
    {
        if String::from_utf8_lossy(&actual).trim()
            == id
                .split_once(':')
                .map(|(_, value)| value)
                .unwrap_or_default()
        {
            return Err(conflict(
                "The native terminal still exists; open it to end it or detach",
            ));
        }
    }
    state
        .store
        .run(move |store| store.close_terminal(&id, now_ms()))
        .await?;
    Ok(Json(
        json!({"status":"forgotten","native_process_changed":false}),
    ))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Create {
    command_id: String,
    workspace_id: String,
    profile: String,
    name: String,
    native_action: Option<String>,
    session_id: Option<String>,
    runtime_epoch: Option<String>,
    history_generation: Option<String>,
}

fn session_args(
    profile: &str,
    action: Option<&str>,
    id: Option<&str>,
) -> Result<Vec<String>, ApiError> {
    if action.is_none() && id.is_none() {
        return Ok(Vec::new());
    }
    let id = id.unwrap_or("");
    let valid = id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        });
    if !valid {
        return Err(conflict("请填写完整的原生会话 UUID"));
    }
    match (profile, action) {
        ("claude", Some("attach")) => Ok(args(&["attach", id])),
        ("codex", Some("shared_tui")) => Ok(args(&["resume", id])),
        ("claude" | "grok", Some("resume")) => Ok(args(&["--resume", id])),
        _ => Err(conflict("该工具不支持此接入方式")),
    }
}
pub(crate) async fn create(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Json(input): Json<Create>,
) -> Result<Json<Value>, ApiError> {
    let _create = state.terminals.create_gate.lock().await;
    if input.command_id.is_empty() || input.command_id.len() > 128 {
        return Err(conflict("A stable terminal launch command ID is required"));
    }
    if input.name.is_empty() || input.name.len() > 128 {
        return Err(conflict("Use a terminal name of 1-128 bytes"));
    }
    let mut extra = session_args(
        &input.profile,
        input.native_action.as_deref(),
        input.session_id.as_deref(),
    )?;
    let mut canonical = json!({"workspace_id":input.workspace_id,"profile":input.profile,"name":input.name,"actor":actor_id(&principal)});
    if !extra.is_empty() {
        canonical["native_action"] = json!(input.native_action);
        canonical["session_id"] = json!(input.session_id);
    }
    let shared_tui = input.native_action.as_deref() == Some("shared_tui");
    if shared_tui {
        canonical["runtime_epoch"] = json!(input.runtime_epoch);
        canonical["history_generation"] = json!(input.history_generation);
    }
    let session = format!("rove-{}", &crate::identity::hash(&input.command_id)[..32]);
    let socket = state.terminals.own_socket();
    let key = input.command_id.clone();
    if let Some((saved, mut receipt)) = state
        .store
        .run(move |store| store.managed_command(&key))
        .await?
    {
        let saved: Value = serde_json::from_str(&saved)
            .map_err(|_| conflict("Launch command ID belongs to another operation"))?;
        if saved["kind"] != "terminal_create" || saved["command"] != canonical {
            return Err(conflict(
                "Launch command ID already contains different settings",
            ));
        }
        if receipt.status == "dispatching" || receipt.status == "uncertain" {
            let exact_session = format!("={session}");
            let native_id = native(
                Some(&socket),
                args(&["display-message", "-p", "-t", &exact_session, IDENTITY]),
            )
            .await
            .ok()
            .map(|bytes| String::from_utf8_lossy(&bytes).trim().to_owned())
            .filter(|value| native_identity(value));
            if let Some(identity) = native_id {
                let id = format!("own:{identity}");
                receipt.status = "native_accepted".into();
                receipt.task_id = Some(id.clone());
                receipt.message = None;
                let name = input.name.clone();
                let profile = input.profile.clone();
                let path = saved["path"].as_str().unwrap_or_default().to_owned();
                let finished = receipt.clone();
                state
                    .store
                    .run(move |store| {
                        store.terminal_started(&id, &name, &path, &profile, &finished, now_ms())
                    })
                    .await?;
            } else {
                receipt.status = "uncertain".into();
                receipt.message=Some("The previous launch outcome is unknown. Refresh the terminal list; this command will not launch another CLI.".into());
            }
        }
        if receipt.status != "native_accepted" {
            return Ok(Json(json!(receipt)));
        }
        return Ok(Json(
            json!({"id":receipt.task_id,"session":session,"mode":"native_terminal","status":"native_accepted","command_id":receipt.command_id}),
        ));
    }
    let path = if shared_tui {
        let epoch = input
            .runtime_epoch
            .ok_or_else(|| conflict("缺少执行代次"))?;
        let history = input
            .history_generation
            .ok_or_else(|| conflict("缺少历史代次"))?;
        let id = input
            .session_id
            .ok_or_else(|| conflict("缺少原生会话 ID"))?;
        let cwd = crate::codex::routes::engine(&state)?
            .terminal_target(id, epoch.clone(), history)
            .await?;
        // Only a TUI client is launched. Never fall back to a standalone engine.
        extra.extend([
            "--remote".to_owned(),
            crate::codex::remote_endpoint(&epoch).await?,
        ]);
        cwd
    } else {
        let roots = if input.workspace_id.starts_with("dir:") {
            Vec::new()
        } else {
            crate::codex::routes::engine(&state)?.roots().await?
        };
        crate::codex::resolve_workspace(&roots, &input.workspace_id)
            .await?
            .path
    };
    let binary = match input.profile.as_str() {
        "shell" => PathBuf::from("/bin/bash"),
        "claude" | "grok" | "gemini" | "codex" => executable(&input.profile)
            .ok_or_else(|| conflict("The selected native agent is not installed"))?,
        _ => return Err(conflict("Unknown terminal profile")),
    };
    let records = state.store.run(|store| store.terminals()).await?;
    if records.len() >= 32 {
        return Err(error(
            StatusCode::SERVICE_UNAVAILABLE,
            "terminal_budget",
            "Close an existing managed terminal before creating another",
        ));
    }
    state.terminals.ensure_server().await?;
    let mut receipt = rove_core::workbench::WorkReceipt {
        command_id: input.command_id.clone(),
        task_id: Some("terminal-launch".into()),
        status: "dispatching".into(),
        message: None,
    };
    let payload = json!({"kind":"terminal_create","command":canonical,"path":path}).to_string();
    let accepted = receipt.clone();
    state
        .store
        .run(move |store| {
            store.accept_managed_command("terminal-launch", &payload, &accepted, now_ms())
        })
        .await?;
    let mut argv = args(&[
        "new-session",
        "-d",
        "-P",
        "-F",
        IDENTITY,
        "-s",
        &session,
        "-c",
        &path,
        "-x",
        "120",
        "-y",
        "32",
        "-e",
        &format!(
            "PATH={}",
            std::env::var("ROVE_TERMINAL_PATH")
                .or_else(|_| std::env::var("PATH"))
                .unwrap_or_default()
        ),
        "-e",
        &format!(
            "ROVE_HOOK_SOCKET={}",
            state.store.root.join("hook.sock").display()
        ),
    ]);
    if input
        .command_id
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        argv.extend(args(&[
            "-e",
            &format!("ROVE_HOOK_LAUNCH={}", input.command_id),
        ]));
    }
    argv.extend(args(&["/bin/sh", "-c", "exec \"$0\" \"$@\""]));
    argv.push(binary.to_string_lossy().into_owned());
    argv.extend(extra);
    let output = match native(Some(&socket), argv).await {
        Ok(output) => output,
        Err(error) => {
            receipt.status = "uncertain".into();
            receipt.message = Some(error.to_string());
            let saved = receipt.clone();
            state
                .store
                .run(move |store| store.finish_managed_command(&saved))
                .await?;
            return Ok(Json(json!(receipt)));
        }
    };
    let identity = String::from_utf8_lossy(&output).trim().to_owned();
    if !native_identity(&identity) {
        return Err(conflict("tmux returned an invalid pane identity"));
    }
    let pane = identity.split('@').next().unwrap_or_default();
    let _ = native(
        Some(&socket),
        args(&["set-option", "-g", "exit-empty", "on"]),
    )
    .await;
    let _ = native(
        Some(&socket),
        args(&["set-option", "-w", "-t", &pane, "remain-on-exit", "on"]),
    )
    .await;
    let id = format!("own:{identity}");
    receipt.status = "native_accepted".into();
    receipt.task_id = Some(id.clone());
    let key = id.clone();
    state
        .store
        .run(move |store| {
            store.terminal_started(&key, &input.name, &path, &input.profile, &receipt, now_ms())
        })
        .await?;
    Ok(Json(
        json!({"id":id,"session":session,"mode":"native_terminal","status":"native_accepted","command_id":input.command_id}),
    ))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct LeaseInput {
    client_id: String,
    #[serde(default)]
    take_over: bool,
}
pub(crate) async fn lease(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Path(id): Path<String>,
    Json(input): Json<LeaseInput>,
) -> Result<Json<Value>, ApiError> {
    if input.client_id.is_empty() || input.client_id.len() > 128 {
        return Err(conflict("A bounded client identity is required"));
    }
    let handle = state.terminals.get(&id).await?;
    let _gate = handle.gate.lock().await;
    let mut terminal = handle.state.lock().await;
    if terminal.lease.as_ref().is_some_and(|lease| {
        lease.expires > Instant::now()
            && (lease.client != input.client_id || lease.owner != actor_id(&principal))
    }) && !(input.take_over && principal.admin())
    {
        return Err(conflict("Another Rove client holds the input lease"));
    }
    let token = crate::identity::secret(32)?;
    terminal.generation += 1;
    terminal.lease = Some(Lease {
        hash: crate::identity::hash(&token),
        client: input.client_id,
        owner: actor_id(&principal),
        expires: Instant::now() + Duration::from_secs(30),
        sequence: 0,
    });
    let value = terminal.lease_value();
    terminal.emit(json!({"type":"terminal_lease","lease":value}));
    Ok(Json(json!({"lease":value,"token":token})))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Operation {
    client_id: String,
    lease_token: String,
    generation: u64,
    #[serde(default)]
    command_id: String,
    #[serde(default)]
    data: String,
    #[serde(default)]
    cols: u16,
    #[serde(default)]
    rows: u16,
    #[serde(default)]
    size_version: u64,
    #[serde(default)]
    sequence: u64,
}
pub(crate) async fn operate(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Path((id, kind)): Path<(String, String)>,
    Json(input): Json<Operation>,
) -> Result<Json<Value>, ApiError> {
    if !matches!(
        kind.as_str(),
        "input" | "resize" | "renew" | "release" | "close"
    ) {
        return Err(conflict("Unknown terminal operation"));
    }
    let handle = state.terminals.get(&id).await?;
    let _gate = handle.gate.lock().await;
    if kind == "renew" || kind == "release" {
        let mut terminal = handle.state.lock().await;
        terminal.check(&principal, &input)?;
        if kind == "release" {
            terminal.lease = None;
        } else if let Some(lease) = terminal.lease.as_mut() {
            lease.expires = Instant::now() + Duration::from_secs(30);
        }
        let value = terminal.lease_value();
        terminal.emit(json!({"type":"terminal_lease","lease":value}));
        return Ok(Json(json!({"lease":value})));
    }
    if input.command_id.is_empty() || input.command_id.len() > 128 {
        return Err(conflict("A stable command identity is required"));
    }
    let bytes = STANDARD
        .decode(&input.data)
        .map_err(|_| conflict("Input must be valid base64 bytes"))?;
    if bytes.len() > 4096 {
        return Err(error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "terminal_payload",
            "Terminal input is limited to 4096 bytes",
        ));
    }
    let canonical=json!({"terminal":id,"kind":kind,"generation":input.generation,"sequence":input.sequence,"size_version":input.size_version,"cols":input.cols,"rows":input.rows,"data_sha256":crate::identity::hash(&input.data)}).to_string();
    let command_id = input.command_id.clone();
    if let Some((saved, mut receipt)) = state
        .store
        .run(move |store| store.managed_command(&command_id))
        .await?
    {
        if saved != canonical {
            return Err(conflict(
                "Command identity already contains different terminal input",
            ));
        }
        if receipt.status == "dispatching" {
            receipt.status = "uncertain".into();
        }
        return Ok(Json(json!(receipt)));
    }
    let epoch = {
        let terminal = handle.state.lock().await;
        terminal.check(&principal, &input)?;
        if kind == "input"
            && (input.sequence
                != terminal
                    .lease
                    .as_ref()
                    .map(|lease| lease.sequence + 1)
                    .unwrap_or(1)
                || input.command_id
                    != format!(
                        "t-{}-{}-{}",
                        terminal.epoch, input.generation, input.sequence
                    ))
        {
            return Err(conflict(
                "Terminal input sequence is stale or discontinuous; inspect the screen before sending new input",
            ));
        }
        if kind == "resize"
            && (input.cols < 20
                || input.cols > 240
                || input.rows < 5
                || input.rows > 100
                || input.size_version != terminal.size_version)
        {
            return Err(conflict("Invalid size or stale size version"));
        }
        terminal.epoch.clone()
    };
    if kind == "close" && !id.starts_with("own:") {
        return Err(conflict(
            "Rove only closes terminals it created; detach to leave an external terminal",
        ));
    }
    let mut receipt = rove_core::workbench::WorkReceipt {
        command_id: input.command_id.clone(),
        task_id: Some(format!("terminal:{id}")),
        status: "dispatching".into(),
        message: None,
    };
    let saved = receipt.clone();
    let journal_task = saved.task_id.clone().unwrap_or_default();
    state
        .store
        .run(move |store| {
            store.prepare_terminal_journal(&journal_task)?;
            store.accept_managed_command(&epoch, &canonical, &saved, now_ms())
        })
        .await?;
    if kind == "input" {
        if let Some(lease) = handle.state.lock().await.lease.as_mut() {
            lease.sequence = input.sequence;
        }
    }
    let argv = match kind.as_str() {
        "input" => {
            let mut argv = args(&["send-keys", "-t", &handle.pane, "-H"]);
            argv.extend(bytes.iter().map(|byte| format!("{byte:02x}")));
            argv
        }
        "resize" => args(&[
            "resize-pane",
            "-t",
            &handle.pane,
            "-x",
            &input.cols.to_string(),
            "-y",
            &input.rows.to_string(),
        ]),
        _ => args(&["kill-pane", "-t", &handle.pane]),
    };
    // Fence native mutation in the same tmux command queue: pane numbers can be
    // reused when a tmux server restarts, so also compare its process lifetime.
    let identity = id
        .split_once(':')
        .map(|(_, value)| value)
        .unwrap_or_default();
    let condition = format!("#{{==:{IDENTITY},{identity}}}");
    let guarded = args(&[
        "if-shell",
        "-F",
        "-t",
        &handle.pane,
        &condition,
        &argv.join(" "),
        "display-message -p ROVE_STALE_TARGET",
    ]);
    match native(handle.socket.as_ref(), guarded).await {
        Ok(output) if output.starts_with(b"ROVE_STALE_TARGET") => {
            receipt.status = "rejected".into();
            receipt.message = Some("Native terminal identity changed; input was not sent".into());
            handle.cancel.send_replace(true);
        }
        Ok(_) => {
            receipt.status = "native_accepted".into();
            let mut terminal = handle.state.lock().await;
            if kind == "resize" {
                terminal.size_version += 1;
            }
            if kind == "close" {
                terminal.lease = None;
                let key = id.clone();
                state
                    .store
                    .run(move |store| store.close_terminal(&key, now_ms()))
                    .await?;
            }
            let value = terminal.lease_value();
            terminal.emit(json!({"type":"terminal_lease","lease":value}));
        }
        Err(error) => {
            receipt.status = "uncertain".into();
            receipt.message = Some(error.to_string());
        }
    }
    let saved = receipt.clone();
    state
        .store
        .run(move |store| store.finish_managed_command(&saved))
        .await?;
    Ok(Json(json!(receipt)))
}
pub(crate) async fn upgrade(
    State(state): State<AppState>,
    Path(id): Path<String>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    crate::stream::check_origin(&headers)?;
    let permit = state.handshakes.clone().try_acquire_owned().map_err(|_| {
        error(
            StatusCode::SERVICE_UNAVAILABLE,
            "overloaded",
            "Too many pending WebSocket handshakes",
        )
    })?;
    Ok(ws
        .max_message_size(4096)
        .on_upgrade(move |mut socket| async move {
            serve(&mut socket, &state, &id, permit).await;
            let _ = timeout(Duration::from_secs(5), socket.send(Message::Close(None))).await;
        }))
}
async fn send(socket: &mut WebSocket, value: &Value) -> bool {
    timeout(
        Duration::from_secs(5),
        socket.send(Message::Text(value.to_string().into())),
    )
    .await
    .is_ok_and(|result| result.is_ok())
}
async fn serve(
    socket: &mut WebSocket,
    state: &AppState,
    id: &str,
    permit: tokio::sync::OwnedSemaphorePermit,
) {
    let mut revocations = state.identity.revocations.subscribe();
    let mut shutdown = state.store.shutdown.subscribe();
    let token = match timeout(Duration::from_secs(5), socket.recv()).await {
        Ok(Some(Ok(Message::Text(text)))) => serde_json::from_str::<Value>(&text)
            .ok()
            .filter(|value| value["type"] == "authenticate")
            .and_then(|value| value["token"].as_str().map(str::to_owned)),
        _ => None,
    };
    let Some(token) = token else {
        return;
    };
    let Ok(principal) = state.identity.authenticate(&token).await else {
        let _ = send(socket, &json!({"type":"error","code":"unauthorized"})).await;
        return;
    };
    let Some(_subscription) = state.streams.reserve(&principal.id) else {
        let _ = send(socket, &json!({"type":"error","code":"overloaded"})).await;
        return;
    };
    drop(permit);
    let (snapshot, mut updates) = match state.terminals.snapshot(id).await {
        Ok(value) => value,
        Err(error) => {
            let _ = send(socket, &json!({"type":"error","message":error.to_string()})).await;
            return;
        }
    };
    if !send(socket, &snapshot).await {
        return;
    }
    let mut heartbeat = tokio::time::interval(Duration::from_secs(15));
    let mut seen = Instant::now();
    loop {
        tokio::select! {
            _=shutdown.changed()=>return,
            _=revocations.changed()=>{if !state.identity.active(&principal).await{return;}},
            frame=updates.recv()=>{match frame{Ok(frame)=>{if timeout(Duration::from_secs(5),socket.send(Message::Text(frame.as_ref().to_owned().into()))).await.map_or(true,|value|value.is_err()){return;}},Err(_)=>{let _=send(socket,&json!({"type":"resync_required","code":"slow_consumer"})).await;return;}}},
            frame=socket.recv()=>{match frame{Some(Ok(Message::Ping(_)|Message::Pong(_)))=>seen=Instant::now(),_=>return,}},
            _=heartbeat.tick()=>{if seen.elapsed()>Duration::from_secs(45){return;}if timeout(Duration::from_secs(5),socket.send(Message::Ping(Vec::new().into()))).await.map_or(true,|value|value.is_err()){return;}}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_session_arguments_are_explicit_and_scoped() {
        let id = "00112233-4455-6677-8899-aabbccddeeff";
        assert_eq!(
            session_args("claude", Some("attach"), Some(id)).unwrap(),
            ["attach", id]
        );
        assert_eq!(
            session_args("codex", Some("shared_tui"), Some(id)).unwrap(),
            ["resume", id]
        );
        assert!(session_args("codex", Some("resume"), Some(id)).is_err());
        assert!(session_args("codex", Some("shared_tui"), Some("--help")).is_err());
        assert_eq!(
            session_args("grok", Some("resume"), Some(id)).unwrap(),
            ["--resume", id]
        );
        assert!(session_args("grok", Some("attach"), Some(id)).is_err());
        assert!(session_args("shell", Some("resume"), Some(id)).is_err());
        assert!(session_args("claude", None, Some(id)).is_err());
        assert!(session_args("claude", Some("resume"), Some("--help")).is_err());
        assert!(session_args("grok", None, None).unwrap().is_empty());
    }
    use axum::{
        body::{Body, to_bytes},
        http::Request,
    };
    use tower::ServiceExt;

    struct Cleanup(PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = std::process::Command::new("tmux")
                .arg("-S")
                .arg(&self.0)
                .arg("kill-server")
                .output();
        }
    }
    async fn request(app: axum::Router, path: &str, body: Value) -> (StatusCode, Value) {
        let response = app
            .oneshot(
                Request::post(path)
                    .header("authorization", "Bearer terminal-test-token")
                    .header("content-type", "application/json")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();
        let status = response.status();
        let bytes = to_bytes(response.into_body(), 300000).await.unwrap();
        (status, serde_json::from_slice(&bytes).unwrap())
    }
    #[test]
    fn control_octets_preserve_split_utf8_and_escape_bytes() {
        assert_eq!(
            decode(br"\344\275\240\033[31m\134"),
            vec![0xe4, 0xbd, 0xa0, 27, b'[', b'3', b'1', b'm', b'\\']
        );
        assert!(!native_identity("%0@12@34@56;kill-server"));
        assert!(!native_identity("%0@12"));
        assert!(native_identity("%123@12@34@56"));
    }
    #[tokio::test]
    async fn real_tmux_snapshot_lease_deduplication_and_detach_preserve_native_execution() {
        let dir = tempfile::tempdir().unwrap();
        let store = StoreHandle::open(dir.path().join("rove.db"), false)
            .await
            .unwrap();
        let socket = dir.path().join("terminal.sock");
        let _cleanup = Cleanup(socket.clone());
        let output = native(
            Some(&socket),
            args(&[
                "new-session",
                "-d",
                "-P",
                "-F",
                IDENTITY,
                "-s",
                "fixture",
                "/bin/bash",
                "--noprofile",
                "--norc",
            ]),
        )
        .await
        .unwrap();
        let identity = String::from_utf8_lossy(&output).trim().to_owned();
        assert!(native_identity(&identity), "{identity}");
        let id = format!("own:{identity}");
        let hub = Terminals::new(store.clone());
        let (snapshot, mut updates) = hub.snapshot(&id).await.unwrap();
        assert_eq!(snapshot["type"], "terminal_snapshot");
        let app = crate::app(store.clone(), "terminal-test-token").unwrap();
        let path = format!("/v1/terminals/{id}");
        let (status, first) = request(
            app.clone(),
            &format!("{path}/lease"),
            json!({"client_id":"first"}),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{first}");
        assert_eq!(
            request(
                app.clone(),
                &format!("{path}/lease"),
                json!({"client_id":"second"})
            )
            .await
            .0,
            StatusCode::CONFLICT
        );
        let input = json!({"client_id":"first","lease_token":first["token"],"generation":first["lease"]["generation"],"sequence":1,"command_id":format!("t-{}-1-1",first["lease"]["epoch"].as_str().unwrap()),"data":STANDARD.encode(b"printf 'ROVE_NATIVE_OK\\n'\r")});
        let (status, receipt) =
            request(app.clone(), &format!("{path}/actions/input"), input.clone()).await;
        assert_eq!(status, StatusCode::OK, "{receipt}");
        assert_eq!(receipt["status"], "native_accepted", "{receipt}");
        assert_eq!(
            request(app.clone(), &format!("{path}/actions/input"), input.clone())
                .await
                .1,
            receipt
        );
        let mut changed = input.clone();
        changed["data"] = json!(STANDARD.encode(b"wrong\r"));
        assert_eq!(
            request(app.clone(), &format!("{path}/actions/input"), changed)
                .await
                .0,
            StatusCode::CONFLICT
        );
        let mut stale_sequence = input.clone();
        stale_sequence["sequence"] = json!(0);
        stale_sequence["command_id"] = json!(format!(
            "t-{}-1-0",
            first["lease"]["epoch"].as_str().unwrap()
        ));
        assert_eq!(
            request(
                app.clone(),
                &format!("{path}/actions/input"),
                stale_sequence
            )
            .await
            .0,
            StatusCode::CONFLICT
        );
        timeout(Duration::from_secs(5), async {
            let mut bytes = Vec::new();
            while !String::from_utf8_lossy(&bytes).contains("ROVE_NATIVE_OK") {
                let event: Value = serde_json::from_str(&updates.recv().await.unwrap()).unwrap();
                if let Some(data) = event["data"].as_str() {
                    bytes.extend(STANDARD.decode(data).unwrap());
                }
            }
        })
        .await
        .unwrap();
        let (_, second) = request(
            app.clone(),
            &format!("{path}/lease"),
            json!({"client_id":"second","take_over":true}),
        )
        .await;
        let mut stale = input.clone();
        stale["command_id"] = json!("stale-lease");
        assert_eq!(
            request(app.clone(), &format!("{path}/actions/input"), stale)
                .await
                .0,
            StatusCode::CONFLICT
        );
        let resize = json!({"client_id":"second","lease_token":second["token"],"generation":second["lease"]["generation"],"command_id":"resize-once","cols":100,"rows":30,"size_version":0});
        assert_eq!(
            request(
                app.clone(),
                &format!("{path}/actions/resize"),
                resize.clone()
            )
            .await
            .1["status"],
            "native_accepted"
        );
        let mut stale_size = resize;
        stale_size["command_id"] = json!("resize-stale");
        assert_eq!(
            request(app, &format!("{path}/actions/resize"), stale_size)
                .await
                .0,
            StatusCode::CONFLICT
        );
        let observed = hub.get(&id).await.unwrap();
        store.shutdown_streams();
        timeout(Duration::from_secs(5), async {
            while !observed.state.lock().await.closed {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert!(
            native(
                Some(&socket),
                args(&[
                    "display-message",
                    "-p",
                    "-t",
                    identity.split('@').next().unwrap(),
                    IDENTITY
                ])
            )
            .await
            .is_ok()
        );
        let next_store = StoreHandle::open(dir.path().join("rove.db"), false)
            .await
            .unwrap();
        let next = Terminals::new(next_store.clone());
        assert!(next.snapshot(&id).await.is_ok());
        let wrong = id
            .rsplit_once('@')
            .map(|(prefix, _)| format!("{prefix}@0"))
            .unwrap();
        assert!(next.snapshot(&wrong).await.is_err());
        next_store.shutdown_streams();
    }
}
