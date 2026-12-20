mod conversation;
mod image_refs;
mod management;
mod projection;
mod questions;
pub(crate) mod routes;
mod shared;
#[cfg(test)]
mod tests;
mod transport;

use crate::{StoreHandle, now_ms};
use axum::extract::ws::Utf8Bytes;
use management::validate_model;
use rove_core::workbench::{TaskView, WorkReceipt, Workspace};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::Arc,
    time::Duration,
};
use thiserror::Error;
use tokio::{
    process::Child,
    sync::{broadcast, mpsc, oneshot},
    time::{Instant, interval},
};

const MAX_TASKS: usize = 32;
const MAX_RPC: usize = 32;
const MAX_NATIVE_FRAME: usize = 2 * 1024 * 1024;
const RPC_TIMEOUT: Duration = Duration::from_secs(30);
type Reply<T> = oneshot::Sender<Result<T, CodexError>>;

#[derive(Debug, Clone, Error)]
pub enum CodexError {
    #[error("{0}")]
    Invalid(String),
    #[error("{0}")]
    Conflict(String),
    #[error("{0}")]
    Unavailable(String),
    #[error("{0}")]
    Storage(String),
    #[error("Task not found")]
    NotFound,
    #[error("Service is busy; keep the same command ID when retrying")]
    Overloaded,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkCommand {
    pub command_id: String,
    #[serde(default)]
    pub runtime_epoch: Option<String>,
    #[serde(default)]
    pub workspace_id: Option<String>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub turn_id: Option<String>,
    #[serde(default)]
    pub decision: Option<String>,
    #[serde(default)]
    pub answers: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast: Option<bool>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_generation: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub input: Vec<rove_core::workbench::MessageInput>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collaboration_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub goal: Option<conversation::GoalUpdate>,
}

#[derive(Clone)]
pub struct CodexHandle {
    sender: mpsc::Sender<Action>,
}

pub(crate) struct Update {
    pub task_id: String,
    pub summary: bool,
    pub summary_frame: Option<Utf8Bytes>,
    pub frame: Utf8Bytes,
}

enum Action {
    Turns {
        id: String,
        cursor: Option<String>,
        reply: Reply<Value>,
    },
    List(Reply<Value>),
    Roots(Reply<Vec<Workspace>>),
    TerminalTarget {
        id: String,
        epoch: String,
        history: String,
        reply: Reply<String>,
    },
    Subscribe(String, Reply<(TaskView, broadcast::Receiver<Arc<Update>>)>),
    MediaScope(String, String, Reply<(String, bool)>),
    Execute {
        task_id: Option<String>,
        request_id: Option<String>,
        kind: String,
        command: WorkCommand,
        reply: Reply<WorkReceipt>,
    },
    Stop(Reply<()>),
    History {
        cursor: Option<String>,
        search: Option<String>,
        archived: bool,
        reply: Reply<Value>,
    },
    Page {
        id: String,
        cursor: String,
        reply: Reply<Value>,
    },
    Overview(Reply<(Value, broadcast::Receiver<Arc<Update>>)>),
    Catalog(Reply<Value>),
    Receipt(String, Reply<WorkReceipt>),
    Workspace {
        name: String,
        path: String,
        remove: bool,
        reply: Reply<Value>,
    },
}

struct Pending {
    kind: String,
    task_id: Option<String>,
    command_id: String,
    workspace: Option<Workspace>,
    reply: Vec<Reply<WorkReceipt>>,
    started: Instant,
    text: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    // Omitted keeps the current tier; an explicit null clears it.
    service_tier: Option<Option<String>>,
    collaboration_mode: Option<String>,
}

struct Actor {
    child: Option<Child>,
    input: transport::NativeInput,
    store: StoreHandle,
    epoch: String,
    workspaces: Vec<Workspace>,
    tasks: HashMap<String, TaskView>,
    image_refs: HashMap<String, image_refs::ImageRefs>,
    pending: HashMap<String, Pending>,
    updates: broadcast::Sender<Arc<Update>>,
    serial: u64,
    diagnostic: Option<String>,
    deltas: HashMap<(String, String), String>,
    answers: HashMap<String, (String, String, bool)>,
    shared: bool,
    audio_input: bool,
    version: String,
    hydrated: HashSet<String>,
    subscriptions: HashSet<String>,
    reconnect_at: Instant,
    reconnect_delay: Duration,
    models: Vec<Value>,
    models_at: Option<Instant>,
}

impl CodexHandle {
    pub async fn start(store: StoreHandle, root: PathBuf) -> anyhow::Result<Self> {
        let root = root.canonicalize()?;
        let playground = root.join(".rove/playground");
        std::fs::create_dir_all(&playground)?;
        let connection = transport::Connection::open(&root).await?;
        let native_rx = connection.receiver;
        let saved = store.run(|store| store.managed_tasks()).await?;
        let mut tasks = HashMap::new();
        let mut image_refs = HashMap::new();
        for mut task in saved {
            if task.status == "archived" {
                continue;
            }
            task.status = "offline".into();
            for request in &mut task.requests {
                request.status = "unavailable".into();
            }
            let mut refs = image_refs::ImageRefs::default();
            for item in &task.items {
                refs.observe(item);
            }
            image_refs.insert(task.id.clone(), refs);
            tasks.insert(task.id.clone(), task);
        }
        let (sender, actions) = mpsc::channel(32);
        let updates = store.workbench.clone();
        let mut actor = Actor {
            child: connection.child,
            input: connection.input,
            store,
            epoch: connection.epoch,
            workspaces: vec![
                Workspace {
                    id: "playground".into(),
                    name: "体验工作区".into(),
                    path: playground.to_string_lossy().into_owned(),
                },
                Workspace {
                    id: "rove".into(),
                    name: "Rove 项目".into(),
                    path: root.to_string_lossy().into_owned(),
                },
            ],
            tasks,
            image_refs,
            pending: HashMap::new(),
            updates,
            serial: 0,
            diagnostic: None,
            deltas: HashMap::new(),
            answers: HashMap::new(),
            shared: connection.shared,
            audio_input: crate::voice::native_audio(),
            version: connection.version,
            hydrated: HashSet::new(),
            subscriptions: HashSet::new(),
            reconnect_at: Instant::now(),
            reconnect_delay: Duration::from_secs(1),
            models: Vec::new(),
            models_at: None,
        };
        if let Some(saved) = actor.store.run(|store| store.setting("workspaces")).await? {
            let extra: Vec<Workspace> = serde_json::from_str(&saved)?;
            actor.workspaces.extend(extra.into_iter().take(14));
        }
        let mut native_rx = native_rx;
        if actor.shared {
            actor
                .discover(&mut native_rx)
                .await
                .map_err(anyhow::Error::msg)?;
        }
        tokio::spawn(actor.run(actions, native_rx));
        Ok(Self { sender })
    }

    async fn request<T>(&self, action: impl FnOnce(Reply<T>) -> Action) -> Result<T, CodexError> {
        let (reply, result) = oneshot::channel();
        self.sender
            .try_send(action(reply))
            .map_err(|error| match error {
                mpsc::error::TrySendError::Full(_) => CodexError::Overloaded,
                mpsc::error::TrySendError::Closed(_) => {
                    CodexError::Unavailable("Codex adapter has stopped".into())
                }
            })?;
        result.await.map_err(|_| {
            CodexError::Unavailable(
                "Codex adapter ended before replying; do not resubmit with a new command ID".into(),
            )
        })?
    }

    pub(crate) async fn list(&self) -> Result<Value, CodexError> {
        self.request(Action::List).await
    }
    pub(crate) async fn turns(
        &self,
        id: String,
        cursor: Option<String>,
    ) -> Result<Value, CodexError> {
        self.request(|reply| Action::Turns { id, cursor, reply })
            .await
    }
    pub(crate) async fn subscribe(
        &self,
        id: String,
    ) -> Result<(TaskView, broadcast::Receiver<Arc<Update>>), CodexError> {
        self.request(|reply| Action::Subscribe(id, reply)).await
    }
    pub(crate) async fn media_scope(
        &self,
        id: String,
        path: String,
    ) -> Result<(String, bool), CodexError> {
        self.request(|reply| Action::MediaScope(id, path, reply))
            .await
    }
    pub(crate) async fn execute(
        &self,
        task_id: Option<String>,
        request_id: Option<String>,
        kind: &str,
        command: WorkCommand,
    ) -> Result<WorkReceipt, CodexError> {
        self.request(|reply| Action::Execute {
            task_id,
            request_id,
            kind: kind.into(),
            command,
            reply,
        })
        .await
    }
    pub async fn stop(&self) -> Result<(), CodexError> {
        self.request(Action::Stop).await
    }
    pub(crate) async fn history(
        &self,
        cursor: Option<String>,
        search: Option<String>,
        archived: bool,
    ) -> Result<Value, CodexError> {
        self.request(|reply| Action::History {
            cursor,
            search,
            archived,
            reply,
        })
        .await
    }
    pub(crate) async fn page(&self, id: String, cursor: String) -> Result<Value, CodexError> {
        self.request(|reply| Action::Page { id, cursor, reply })
            .await
    }
    pub(crate) async fn overview(
        &self,
    ) -> Result<(Value, broadcast::Receiver<Arc<Update>>), CodexError> {
        self.request(Action::Overview).await
    }
    pub(crate) async fn catalog(&self) -> Result<Value, CodexError> {
        self.request(Action::Catalog).await
    }
    pub(crate) async fn roots(&self) -> Result<Vec<Workspace>, CodexError> {
        self.request(Action::Roots).await
    }
    pub(crate) async fn terminal_target(
        &self,
        id: String,
        epoch: String,
        history: String,
    ) -> Result<String, CodexError> {
        self.request(|reply| Action::TerminalTarget {
            id,
            epoch,
            history,
            reply,
        })
        .await
    }
    pub(crate) async fn receipt(&self, id: String) -> Result<WorkReceipt, CodexError> {
        self.request(|reply| Action::Receipt(id, reply)).await
    }
    pub(crate) async fn workspace(
        &self,
        name: String,
        path: String,
        remove: bool,
    ) -> Result<Value, CodexError> {
        self.request(|reply| Action::Workspace {
            name,
            path,
            remove,
            reply,
        })
        .await
    }
}

pub(crate) async fn resolve_workspace(
    roots: &[Workspace],
    id: &str,
) -> Result<Workspace, CodexError> {
    if let Some(registered) = roots.iter().find(|w| w.id == id) {
        return Ok(registered.clone());
    }
    let path = id
        .strip_prefix("dir:")
        .filter(|path| path.starts_with('/') && path.len() <= 1024)
        .ok_or_else(|| CodexError::Invalid("请选择电脑上的绝对目录".into()))?;
    let relative = path.trim_start_matches('/').to_owned();
    tokio::task::spawn_blocking(move || crate::files::workspace_file("/", &relative, true))
        .await
        .map_err(|e| CodexError::Unavailable(e.to_string()))?
        .map_err(|_| CodexError::Invalid("目录不存在、不可访问或包含符号链接".into()))?;
    Ok(Workspace {
        id: id.to_owned(),
        name: std::path::Path::new(path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("/")
            .to_owned(),
        path: path.to_owned(),
    })
}

async fn write_native(input: &mut transport::NativeInput, value: &Value) -> Result<(), String> {
    input.send(value).await
}

fn live_epoch(engine: &str, execution: &str) -> bool {
    execution == engine
        || execution
            .strip_prefix(engine)
            .is_some_and(|suffix| suffix.starts_with('/'))
}

pub(crate) async fn remote_endpoint(epoch: &str) -> Result<String, CodexError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{FileTypeExt, MetadataExt};
        let socket = transport::codex_home()
            .map_err(|e| CodexError::Unavailable(e.to_string()))?
            .join("app-server-control/app-server-control.sock");
        let meta = tokio::fs::metadata(&socket)
            .await
            .map_err(|e| CodexError::Unavailable(e.to_string()))?;
        let current = format!("shared-{}-{}", meta.dev(), meta.ino());
        if socket.is_absolute()
            && meta.file_type().is_socket()
            && live_epoch(&current, epoch)
            && let Some(path) = socket.to_str()
        {
            return Ok(format!("unix://{path}"));
        }
    }
    Err(CodexError::Conflict("共享服务已变化，请重新同步".into()))
}

impl Actor {
    async fn terminal_target(
        &mut self,
        id: &str,
        epoch: &str,
        history: &str,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<String, CodexError> {
        if !self.shared || self.diagnostic.is_some() || !live_epoch(&self.epoch, epoch) {
            return Err(CodexError::Conflict(
                "原生终端需要已连接的共享 Codex".into(),
            ));
        }
        let loaded = self
            .loaded_threads(native)
            .await
            .map_err(CodexError::Unavailable)?;
        let task = self.tasks.get(id).ok_or(CodexError::NotFound)?;
        if !loaded.contains(id)
            || task.runtime_epoch != epoch
            || task.history_generation != history
            || matches!(task.status.as_str(), "offline" | "archived")
            || !task.requests.is_empty()
        {
            return Err(CodexError::Conflict(
                "会话已变化或有待处理请求，请返回会话核对".into(),
            ));
        }
        Ok(task.workspace.path.clone())
    }

    async fn run(
        mut self,
        mut actions: mpsc::Receiver<Action>,
        mut native: mpsc::Receiver<Result<Value, String>>,
    ) {
        let mut tick = interval(Duration::from_millis(33));
        loop {
            tokio::select! {
                action = actions.recv() => match action {
                    Some(Action::Turns{id,cursor,reply}) => {let result=self.call("thread/turns/list",json!({"threadId":id,"cursor":cursor,"limit":24,"itemsView":"notLoaded","sortDirection":"desc"}),&mut native).await.map_err(CodexError::Unavailable);let _=reply.send(result);}
                    Some(Action::Overview(reply)) => { self.flush_deltas(); let _=reply.send(Ok((self.overview_value(),self.updates.subscribe()))); }
                    Some(Action::Catalog(reply)) => { let value=self.catalog_value(&mut native).await.map_err(CodexError::Unavailable);let _=reply.send(value); }
                    Some(Action::Receipt(id,reply)) => {
                        let result=self.store.run(move|store|store.managed_command(&id)).await.map_err(|error|CodexError::Storage(error.to_string())).and_then(|record|record.map(|(_,receipt)|self.current_receipt(receipt)).ok_or(CodexError::NotFound));
                        let _=reply.send(result);
                    }
                    Some(Action::Workspace{name,path,remove,reply}) => { let value=self.change_workspace(name,path,remove).await;let _=reply.send(value); }
                    Some(Action::Roots(reply)) => { let _ = reply.send(Ok(self.workspaces.clone())); }
                    Some(Action::TerminalTarget { id, epoch, history, reply }) => {
                        let result = self.terminal_target(&id, &epoch, &history, &mut native).await;
                        let _ = reply.send(result);
                    }
                    Some(Action::List(reply)) => {
                        if self.shared && self.diagnostic.is_none() {
                            if let Err(error) = self.discover(&mut native).await { let _ = reply.send(Err(CodexError::Unavailable(error))); continue; }
                        }
                        let mut tasks = self.tasks.values().map(TaskView::summary).collect::<Vec<_>>();
                        tasks.sort_by_key(|task| std::cmp::Reverse(task.updated_at_ms));
                        let _ = reply.send(Ok(json!({"connected":self.diagnostic.is_none(), "provider":"codex", "version":self.version, "mode":if self.shared {"shared_codex"} else {"managed_codex"}, "protocol":if self.shared {"app-server/unix-websocket"} else {"app-server/stdio"}, "capabilities":{"start":true,"prompt":true,"approve":true,"answer":true,"interrupt":true,"rename":true,"archive":true,"delete":true,"review":self.shared,"unarchive":self.shared,"models":true,"live_attach":self.shared,"cold_resume":self.shared,"steer":self.shared,"history":self.shared,"fork":self.shared,"revert":self.shared,"artifacts":true,"terminal":false,"push":self.store.push.is_some(),"web_notifications":true,"ordered_input":true,"image_input":true,"image_output":true,"file_diffs":true,"thread_settings":self.shared,"plan_mode":self.shared,"goals":self.shared,"compact":self.shared}, "workspaces":self.workspaces, "tasks":tasks, "error":self.diagnostic})));
                    }
                    Some(Action::MediaScope(id, path, reply)) => {
                        if self.shared && self.diagnostic.is_none() && !self.hydrated.contains(&id) {
                            if let Err(error) = self.hydrate(&id, &mut native).await { let _ = reply.send(Err(CodexError::Unavailable(error))); continue; }
                        }
                        let _ = reply.send(self.media_scope(&id, &path));
                    }
                    Some(Action::Subscribe(id, reply)) => {
                        if self.shared && self.diagnostic.is_none() && !self.hydrated.contains(&id) {
                            if let Err(error) = self.hydrate(&id, &mut native).await { let _ = reply.send(Err(CodexError::Unavailable(error))); continue; }
                        }
                        self.flush_deltas();
                        let result = self.tasks.get(&id).cloned().ok_or(CodexError::NotFound).map(|task| (task, self.updates.subscribe()));
                        let _ = reply.send(result);
                    }
                    Some(Action::Execute { task_id, request_id, kind, command, reply }) => {
                        if self.shared && let Some(id)=task_id.as_ref() && !self.tasks.contains_key(id) {
                            let command_id=command.command_id.clone();
                            match self.store.run(move|store|store.managed_command(&command_id)).await {
                                Ok(Some(_)) => {},
                                Ok(None) => {if let Err(error)=self.hydrate(id,&mut native).await {let _=reply.send(Err(CodexError::Unavailable(error)));continue;}},
                                Err(error) => {let _=reply.send(Err(CodexError::Storage(error.to_string())));continue;}
                            }
                        }
                        self.execute(task_id, request_id, kind, command, reply).await
                    },
                    Some(Action::Stop(reply)) => {
                        self.disconnect(if self.shared { "Rove detached; the original Codex engine continues running" } else { "Rove stopped its managed Codex process" }).await;
                        self.close_native().await;
                        let _ = reply.send(Ok(()));
                        break;
                    }
                    Some(Action::History { cursor, search, archived, reply }) => {
                        let result = self.history_page(cursor, search, archived, &mut native).await.map_err(CodexError::Unavailable);
                        let _ = reply.send(result);
                    }
                    Some(Action::Page { id, cursor, reply }) => {
                        let result = self.history_items(&id, Some(cursor), &mut native).await.map_err(CodexError::Unavailable);
                        let _ = reply.send(result);
                    }
                    None => { self.close_native().await; break; }
                },
                message = native.recv(), if self.diagnostic.is_none() => match message {
                    Some(Ok(message)) => {
                        if let Err(error) = self.native_message(message).await {
                            self.disconnect(&error).await;
                            self.close_native().await;
                        }
                    }
                    Some(Err(error)) => { self.disconnect(&error).await; self.close_native().await; }
                    None => { self.disconnect("Codex app-server disconnected").await; }
                },
                _ = tick.tick() => {
                    if self.shared && self.diagnostic.is_some() && Instant::now() >= self.reconnect_at {
                        match transport::Connection::existing().await {
                            Ok(connection) => {
                                if let Err(error) = self.reconnect(connection, &mut native).await {
                                    self.disconnect(&error).await;
                                    self.close_native().await;
                                }
                            }
                            Err(error) => { self.diagnostic = Some(error.to_string()); }
                        }
                        self.reconnect_at = Instant::now() + self.reconnect_delay;
                        self.reconnect_delay = (self.reconnect_delay * 2).min(Duration::from_secs(30));
                    }
                    self.flush_deltas();
                    let expired = self.pending.iter().filter(|(_,pending)| pending.started.elapsed() > RPC_TIMEOUT).map(|(id,_)| id.clone()).collect::<Vec<_>>();
                    for id in expired {
                        if let Some(pending) = self.pending.remove(&id) {
                            let receipt = WorkReceipt { command_id:pending.command_id, task_id:pending.task_id, status:"uncertain".into(), message:Some("原生接收结果未知，请勿用新 ID 重发同一操作".into()) };
                            self.finish(&receipt).await;
                            for reply in pending.reply { let _ = reply.send(Ok(receipt.clone())); }
                        }
                    }
                }
            }
        }
    }

    async fn close_native(&mut self) {
        self.input.close().await;
        if let Some(child) = &mut self.child {
            let _ = child.kill().await;
        }
    }

    async fn execute(
        &mut self,
        task_id: Option<String>,
        request_id: Option<String>,
        kind: String,
        command: WorkCommand,
        reply: Reply<WorkReceipt>,
    ) {
        let result = self.begin(task_id, request_id, &kind, &command).await;
        match result {
            Ok(Begin::Existing(receipt)) => {
                let _ = reply.send(Ok(receipt));
            }
            Ok(Begin::Joining(id)) => {
                if let Some(pending) = self.pending.get_mut(&id) {
                    if pending.reply.len() < 8 {
                        pending.reply.push(reply);
                    } else {
                        let _ = reply.send(Err(CodexError::Overloaded));
                    }
                }
            }
            Ok(Begin::Request {
                id,
                message,
                pending,
            }) => {
                let mut pending = *pending;
                pending.reply.push(reply);
                if let Err(error) = write_native(&mut self.input, &message).await {
                    let receipt = WorkReceipt {
                        command_id: pending.command_id,
                        task_id: pending.task_id,
                        status: "uncertain".into(),
                        message: Some(error),
                    };
                    self.finish(&receipt).await;
                    for reply in pending.reply {
                        let _ = reply.send(Ok(receipt.clone()));
                    }
                } else if pending.kind == "decision" {
                    let receipt = WorkReceipt {
                        command_id: pending.command_id,
                        task_id: pending.task_id,
                        status: "dispatching".into(),
                        message: None,
                    };
                    for reply in pending.reply {
                        let _ = reply.send(Ok(receipt.clone()));
                    }
                } else {
                    self.pending.insert(id, pending);
                }
            }
            Err(error) => {
                let _ = reply.send(Err(error));
            }
        }
    }

    async fn begin(
        &mut self,
        task_id: Option<String>,
        request_id: Option<String>,
        kind: &str,
        command: &WorkCommand,
    ) -> Result<Begin, CodexError> {
        if command.command_id.is_empty() || command.command_id.len() > 128 {
            return Err(CodexError::Invalid("Invalid command ID".into()));
        }
        let payload =
            json!({"kind":kind,"task_id":task_id,"request_id":request_id,"command":command})
                .to_string();
        if payload.len() > 16 * 1024 {
            return Err(CodexError::Invalid("Input exceeds 16 KiB".into()));
        }
        let id = command.command_id.clone();
        let existing = self
            .store
            .run(move |store| store.managed_command(&id))
            .await
            .map_err(|error| CodexError::Storage(error.to_string()))?;
        if let Some((saved, receipt)) = existing {
            if saved != payload {
                return Err(CodexError::Conflict(
                    "Command ID was already used for different input".into(),
                ));
            }
            if let Some((rpc_id, _)) = self
                .pending
                .iter()
                .find(|(_, pending)| pending.command_id == command.command_id)
            {
                return Ok(Begin::Joining(rpc_id.clone()));
            }
            return Ok(Begin::Existing(self.current_receipt(receipt)));
        }
        if let Some(error) = &self.diagnostic {
            return Err(CodexError::Unavailable(error.clone()));
        }
        if self.pending.len() >= MAX_RPC {
            return Err(CodexError::Overloaded);
        }
        let native_input = self
            .message_input(task_id.as_deref(), kind, command)
            .await?;
        let mut workspace = None;
        let model = command.model.as_deref().or_else(|| {
            self.tasks
                .get(task_id.as_deref()?)
                .map(|t| t.model.as_str())
        });
        let catalog = self.models.iter().find(|m| match model {
            Some(id) if !id.is_empty() => m["id"] == id,
            _ => m["default"] == true,
        });
        if let Some(effort) = command.effort.as_deref() {
            let advertised = catalog
                .and_then(|m| m["efforts"].as_array())
                .is_some_and(|options| options.iter().any(|e| e["reasoningEffort"] == effort));
            if effort.trim().is_empty()
                || effort.len() > 32
                || effort.chars().any(char::is_control)
                || (kind == "settings"
                    && !advertised
                    && !matches!(
                        effort,
                        "none"
                            | "minimal"
                            | "low"
                            | "medium"
                            | "high"
                            | "xhigh"
                            | "max"
                            | "ultra"
                            | "persistant"
                            | "persistent"
                    ))
            {
                return Err(CodexError::Invalid("不支持的推理强度".into()));
            }
        }
        let service_tier = match command.fast {
            Some(true) => {
                let tier = catalog
                    .and_then(|m| m["fast_tier"].as_str())
                    .ok_or_else(|| {
                        CodexError::Invalid("当前模型未提供 Fast，请刷新模型列表".into())
                    })?;
                Some(Some(tier.to_owned()))
            }
            Some(false) => Some(None),
            None => None,
        };
        let (method, params) = if kind == "create" {
            if self.tasks.len()
                + self
                    .pending
                    .values()
                    .filter(|pending| pending.kind == "create")
                    .count()
                >= MAX_TASKS
            {
                return Err(CodexError::Overloaded);
            }
            let selected = resolve_workspace(
                &self.workspaces,
                command.workspace_id.as_deref().unwrap_or(""),
            )
            .await?;
            let mut params = json!({"cwd":selected.path,"sandbox":"workspace-write","approvalPolicy":"untrusted","developerInstructions":"你正在 Rove 的真实受管会话中工作。默认用简体中文说明结果；使用原生工具执行用户任务，准确报告结果。不要启动额外子代理。"});
            if let Some(model) = &command.model {
                validate_model(model)?;
                params["model"] = json!(model);
            }
            workspace = Some(selected);
            if let Some(effort) = &command.effort {
                params["config"] = json!({"model_reasoning_effort": effort});
            }
            if let Some(tier) = &service_tier {
                params["serviceTier"] = json!(tier);
            }
            ("thread/start", params)
        } else {
            if kind == "fork"
                && self.tasks.len()
                    + self
                        .pending
                        .values()
                        .filter(|pending| matches!(pending.kind.as_str(), "fork" | "create"))
                        .count()
                    >= MAX_TASKS
            {
                return Err(CodexError::Overloaded);
            }
            if kind == "message"
                && self.pending.values().any(|pending| {
                    matches!(pending.kind.as_str(), "message" | "compact")
                        && pending.task_id == task_id
                })
            {
                return Err(CodexError::Conflict(
                    "Wait for the pending message or compaction acknowledgment".into(),
                ));
            }
            let task = self
                .tasks
                .get_mut(task_id.as_deref().ok_or(CodexError::NotFound)?)
                .ok_or(CodexError::NotFound)?;
            if command.runtime_epoch.as_deref() != Some(task.runtime_epoch.as_str())
                || command
                    .history_generation
                    .as_ref()
                    .is_some_and(|generation| generation != &task.history_generation)
                || (!live_epoch(&self.epoch, &task.runtime_epoch)
                    && !(matches!(kind, "resume" | "rename" | "archive" | "unarchive" | "fork")
                        && self.shared
                        && task.status == "offline"))
            {
                return Err(CodexError::Conflict(
                    "This execution is no longer live; create a new task".into(),
                ));
            }
            match kind {
                "settings" => {
                    if !self.shared || matches!(task.status.as_str(), "offline" | "archived") {
                        return Err(CodexError::Unavailable("当前会话不支持原生设置更新".into()));
                    }
                    let mut params = json!({"threadId":task.id});
                    if let Some(model) = command.model.as_deref() {
                        validate_model(model)?;
                        params["model"] = json!(model);
                    }
                    if let Some(effort) = command.effort.as_deref() {
                        params["effort"] = json!(effort);
                    }
                    if let Some(tier) = &service_tier {
                        params["serviceTier"] = json!(tier);
                    }
                    if let Some(mode) = command.collaboration_mode.as_deref() {
                        if !matches!(mode, "default" | "plan") {
                            return Err(CodexError::Invalid("请选择执行或规划".into()));
                        }
                        let model = command.model.as_deref().unwrap_or(&task.model);
                        validate_model(model)?;
                        params["collaborationMode"] = json!({"mode":mode,"settings":{
                            "model":model,"reasoning_effort":command.effort.as_ref().or(task.effort.as_ref()),
                            "developer_instructions":null}});
                    }
                    if command.model.is_none()
                        && command.effort.is_none()
                        && command.collaboration_mode.is_none()
                        && service_tier.is_none()
                    {
                        return Err(CodexError::Invalid("没有要更新的设置".into()));
                    }
                    ("thread/settings/update", params)
                }
                "compact" => {
                    if !self.shared {
                        return Err(CodexError::Unavailable("当前适配器不支持上下文压缩".into()));
                    }
                    if command.history_generation.as_ref() != Some(&task.history_generation)
                        || !matches!(task.status.as_str(), "idle" | "interrupted" | "failed")
                        || !task.requests.is_empty()
                        || self.pending.values().any(|p| p.task_id == task_id)
                    {
                        return Err(CodexError::Conflict(
                            "请同步最新会话，等待当前操作结束后再压缩上下文".into(),
                        ));
                    }
                    ("thread/compact/start", json!({"threadId":task.id}))
                }
                "goal-set" | "goal-clear" => {
                    if !self.shared {
                        return Err(CodexError::Unavailable(
                            "Native goals require the shared Codex adapter".into(),
                        ));
                    }
                    if kind == "goal-set" {
                        (
                            "thread/goal/set",
                            conversation::goal_params(&task.id, command)?,
                        )
                    } else {
                        (
                            "thread/goal/clear",
                            json!({"threadId":task.id,"origin":"user"}),
                        )
                    }
                }
                "fork" => {
                    if !self.shared
                        || matches!(task.status.as_str(), "running" | "starting")
                        || !task.requests.is_empty()
                    {
                        return Err(CodexError::Conflict(
                            "Fork only a settled native conversation".into(),
                        ));
                    }
                    (
                        "thread/fork",
                        json!({"threadId":task.id,"excludeTurns":true,"lastTurnId":command.turn_id}),
                    )
                }
                "revert" => {
                    if !self.shared
                        || !matches!(task.status.as_str(), "idle" | "interrupted" | "failed")
                        || !task.requests.is_empty()
                        || self
                            .pending
                            .values()
                            .any(|pending| pending.task_id == task_id)
                    {
                        return Err(CodexError::Conflict(
                            "Stop the active turn and settle requests before reverting history"
                                .into(),
                        ));
                    }
                    let turn = command
                        .turn_id
                        .as_deref()
                        .filter(|id| !id.is_empty() && id.len() <= 128)
                        .ok_or_else(|| {
                            CodexError::Invalid(
                                "Choose the first turn to remove; workspace files are not reverted"
                                    .into(),
                            )
                        })?;
                    (
                        "thread/revert",
                        json!({"threadId":task.id,"beforeTurnId":turn}),
                    )
                }
                "rename" => {
                    let name = command
                        .text
                        .as_deref()
                        .filter(|name| !name.trim().is_empty() && name.len() <= 200)
                        .ok_or_else(|| {
                            CodexError::Invalid(
                                "Session name must contain 1-200 UTF-8 bytes".into(),
                            )
                        })?;
                    (
                        "thread/name/set",
                        json!({"threadId":task.id,"name":name.trim()}),
                    )
                }
                "archive" => {
                    if matches!(task.status.as_str(), "running" | "starting")
                        || !task.requests.is_empty()
                        || self.pending.values().any(|p| p.task_id == task_id)
                    {
                        return Err(CodexError::Conflict(
                            "Stop the active turn and resolve pending operations before archiving"
                                .into(),
                        ));
                    }
                    ("thread/archive", json!({"threadId":task.id}))
                }
                "delete" => {
                    if matches!(task.status.as_str(), "running" | "starting")
                        || !task.requests.is_empty()
                        || self.pending.values().any(|p| p.task_id == task_id)
                    {
                        return Err(CodexError::Conflict(
                            "停止当前回合并处理待办后再删除会话".into(),
                        ));
                    }
                    ("thread/delete", json!({"threadId":task.id}))
                }
                "review" => {
                    if !self.shared
                        || matches!(task.status.as_str(), "running" | "starting")
                        || !task.requests.is_empty()
                    {
                        return Err(CodexError::Conflict("代码审查需要空闲的共享会话".into()));
                    }
                    (
                        "review/start",
                        json!({
                            "threadId": task.id,
                            "delivery": "inline",
                            "target": {"type":"uncommittedChanges"}
                        }),
                    )
                }
                "unarchive" => {
                    if !self.shared || task.status != "offline" {
                        return Err(CodexError::Conflict(
                            "Only archived offline history can be restored".into(),
                        ));
                    }
                    ("thread/unarchive", json!({"threadId":task.id}))
                }
                "resume" => {
                    if !self.shared || task.status != "offline" {
                        return Err(CodexError::Conflict(
                            "Only an offline native history can be resumed".into(),
                        ));
                    }
                    (
                        "thread/resume",
                        json!({"threadId":task.id,"excludeTurns":true}),
                    )
                }
                "message" => {
                    if !task.requests.is_empty() {
                        return Err(CodexError::Conflict(
                            "Respond to the current native requests first".into(),
                        ));
                    }
                    if self.shared && task.status == "running" {
                        if command.model.is_some()
                            || command.effort.is_some()
                            || command.fast.is_some()
                            || command.collaboration_mode.is_some()
                        {
                            return Err(CodexError::Conflict(
                                "Model settings can change only between turns".into(),
                            ));
                        }
                        if task.turn_id.is_none() || command.turn_id != task.turn_id {
                            return Err(CodexError::Conflict(
                                "The active turn changed; refresh before steering".into(),
                            ));
                        }
                        (
                            "turn/steer",
                            json!({"threadId":task.id,"expectedTurnId":task.turn_id,"input":native_input,"clientUserMessageId":command.command_id}),
                        )
                    } else {
                        if !matches!(task.status.as_str(), "idle" | "failed" | "interrupted") {
                            return Err(CodexError::Conflict(
                                "Wait for the current turn or stop it first".into(),
                            ));
                        }
                        let mut params = json!({"threadId":task.id,"input":native_input,"clientUserMessageId":command.command_id});
                        if let Some(model) = &command.model {
                            validate_model(model)?;
                            params["model"] = json!(model);
                        }
                        if let Some(effort) = &command.effort {
                            params["effort"] = json!(effort);
                        }
                        if let Some(tier) = &service_tier {
                            params["serviceTier"] = json!(tier);
                        }
                        if let Some(mode) = &command.collaboration_mode {
                            if !self.shared {
                                return Err(CodexError::Unavailable(
                                    "Native collaboration modes require the shared Codex adapter"
                                        .into(),
                                ));
                            }
                            if !matches!(mode.as_str(), "plan" | "default") {
                                return Err(CodexError::Invalid(
                                    "Choose plan or default mode".into(),
                                ));
                            }
                            let model = command.model.as_deref().unwrap_or(&task.model);
                            validate_model(model)?;
                            params["collaborationMode"] = json!({"mode":mode,"settings":{"model":model,"reasoning_effort":command.effort,"developer_instructions":null}});
                        }
                        ("turn/start", params)
                    }
                }
                "interrupt" => {
                    if !matches!(task.status.as_str(), "running" | "starting")
                        || task.turn_id.is_none()
                        || command.turn_id != task.turn_id
                    {
                        return Err(CodexError::Conflict(
                            "The target turn is no longer running".into(),
                        ));
                    }
                    (
                        "turn/interrupt",
                        json!({"threadId":task.id,"turnId":task.turn_id}),
                    )
                }
                "decision" => {
                    let request = task
                        .requests
                        .iter()
                        .find(|request| Some(&request.id) == request_id.as_ref())
                        .ok_or_else(|| {
                            CodexError::Conflict("This request has already been resolved".into())
                        })?;
                    if request.status != "open" {
                        return Err(CodexError::Conflict(
                            "This request already has a decision".into(),
                        ));
                    }
                    let result = projection::decision_result(request, command)?;
                    if request.id.starts_with("async:") {
                        if task.status != "running"
                            || task.turn_id.as_ref() != Some(&request.turn_id)
                        {
                            return Err(CodexError::Conflict("问题所属回合已结束".into()));
                        }
                        let text = questions::answer(request, &result)?;
                        (
                            "turn/steer",
                            json!({"threadId":task.id,"expectedTurnId":request.turn_id,
                            "input":[{"type":"text","text":text,"text_elements":[]}],"clientUserMessageId":command.command_id}),
                        )
                    } else {
                        ("", json!({"id":request.native_id,"result":result}))
                    }
                }
                _ => return Err(CodexError::Invalid("Unsupported operation".into())),
            }
        };
        let receipt = WorkReceipt {
            command_id: command.command_id.clone(),
            task_id: task_id.clone(),
            status: "dispatching".into(),
            message: None,
        };
        let saved = receipt.clone();
        let epoch = self.epoch.clone();
        self.store
            .run(move |store| store.accept_managed_command(&epoch, &payload, &saved, now_ms()))
            .await
            .map_err(|error| CodexError::Storage(error.to_string()))?;
        if let Some(task_id) = &task_id {
            if let Some(task) = self.tasks.get_mut(task_id) {
                if kind == "message" {
                    if task.status != "running" {
                        task.status = "starting".into();
                    }
                    task.error = None;
                    if task.items.is_empty() {
                        task.title = command
                            .text
                            .as_deref()
                            .or_else(|| {
                                command.input.iter().find_map(|part| match part {
                                    rove_core::workbench::MessageInput::Text { text }
                                        if !text.trim().is_empty() =>
                                    {
                                        Some(text.as_str())
                                    }
                                    _ => None,
                                })
                            })
                            .unwrap_or("图片消息")
                            .chars()
                            .take(36)
                            .collect();
                    }
                }
                if kind == "decision" {
                    if let Some(request) = task
                        .requests
                        .iter_mut()
                        .find(|request| Some(&request.id) == request_id.as_ref())
                    {
                        request.status = "sending".into();
                        request.command_id = Some(command.command_id.clone());
                    }
                }
            }
            self.publish_state(task_id);
        }
        self.serial += 1;
        let id = format!("rove-{}", self.serial);
        let kind = if kind == "decision" && method == "turn/steer" {
            "async_answer"
        } else {
            kind
        };
        let message = if kind == "decision" {
            params
        } else {
            json!({"id":id,"method":method,"params":params})
        };
        Ok(Begin::Request {
            id,
            message,
            pending: Box::new(Pending {
                kind: kind.into(),
                task_id,
                command_id: command.command_id.clone(),
                workspace,
                reply: Vec::new(),
                started: Instant::now(),
                text: command.text.clone(),
                model: command.model.clone(),
                effort: command.effort.clone(),
                service_tier,
                collaboration_mode: command.collaboration_mode.clone(),
            }),
        })
    }

    async fn finish(&self, receipt: &WorkReceipt) {
        let saved = receipt.clone();
        if let Err(error) = self
            .store
            .run(move |store| store.finish_managed_command(&saved))
            .await
        {
            eprintln!("managed receipt: {error}");
        }
    }

    async fn checkpoint(&self, id: &str) -> Result<(), String> {
        if let Some(task) = self.tasks.get(id) {
            let task = task.clone();
            self.store
                .run(move |store| store.save_managed_task(&task))
                .await
                .map_err(|error| error.to_string())?;
        }
        Ok(())
    }

    fn publish(&mut self, id: &str, event: Value, summary: bool) {
        if let Some(task) = self.tasks.get_mut(id) {
            task.cursor += 1;
            task.updated_at_ms = now_ms();
            let frame = json!({"type":"update","task_id":id,"cursor":task.cursor.to_string(),"event":event}).to_string();
            let frame = if frame.len() > 128 * 1024 {
                json!({"type":"resync_required","code":"frame_limit"}).to_string()
            } else {
                frame
            };
            let summary_frame = summary.then(|| {
                json!({"type":"summary","task":task.summary()})
                    .to_string()
                    .into()
            });
            let _ = self.updates.send(Arc::new(Update {
                task_id: id.into(),
                summary,
                summary_frame,
                frame: frame.into(),
            }));
        }
    }

    fn publish_state(&mut self, id: &str) {
        if let Some(task) = self.tasks.get(id) {
            self.publish(id, json!({"type":"state","task":task.summary(),"turn_id":task.turn_id,"requests":task.requests,"error":task.error,"collaboration_mode":task.collaboration_mode,"effort":task.effort,"service_tier":task.service_tier,"token_usage":task.token_usage,"goal":task.goal}), true);
        }
    }

    fn flush_deltas(&mut self) {
        for ((task_id, item_id), delta) in std::mem::take(&mut self.deltas) {
            for chunk in projection::chunks(&delta, 4096) {
                self.publish(
                    &task_id,
                    json!({"type":"delta","item_id":item_id,"text":chunk}),
                    false,
                );
            }
        }
    }

    async fn disconnect(&mut self, error: &str) {
        self.answers.clear();
        self.flush_deltas();
        self.diagnostic = Some(error.into());
        self.reconnect_at = Instant::now() + Duration::from_secs(1);
        self.reconnect_delay = Duration::from_secs(1);
        for (_, pending) in self.pending.drain().collect::<Vec<_>>() {
            let receipt = WorkReceipt {
                command_id: pending.command_id,
                task_id: pending.task_id,
                status: "uncertain".into(),
                message: Some(error.into()),
            };
            self.finish(&receipt).await;
            for reply in pending.reply {
                let _ = reply.send(Ok(receipt.clone()));
            }
        }
        for id in self.tasks.keys().cloned().collect::<Vec<_>>() {
            if let Some(task) = self.tasks.get_mut(&id) {
                task.status = "offline".into();
                task.runtime_epoch = format!("history-{}", task.runtime_epoch);
                task.error = Some(error.into());
                for request in &mut task.requests {
                    request.status = "unavailable".into();
                }
            }
            self.publish_state(&id);
            let _ = self.checkpoint(&id).await;
        }
    }
}

enum Begin {
    Existing(WorkReceipt),
    Joining(String),
    Request {
        id: String,
        message: Value,
        pending: Box<Pending>,
    },
}
