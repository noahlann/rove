//! Opt-in synchronous native permission requests. Observation hooks never enter here.
use crate::{ApiError, AppState, StoreHandle, hooks::Hooks, identity, now_ms};
use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::oneshot;

struct Pending {
    details: Value,
    expires: i64,
    reply: oneshot::Sender<bool>,
}

#[derive(Default)]
pub(crate) struct Prompts {
    live: Mutex<HashMap<String, Pending>>,
    receipts: Mutex<VecDeque<(String, Decision)>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Native {
    provider: String,
    session_id: String,
    cwd: String,
    tool_name: String,
    tool_input: Value,
}

#[derive(Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct Decision {
    allow: bool,
    command_id: String,
}

fn stale() -> ApiError {
    ApiError::new(
        StatusCode::CONFLICT,
        "prompt_closed",
        "Native request expired, disconnected, or already decided",
    )
}
async fn publish(
    store: &StoreHandle,
    id: &str,
    expires: i64,
    status: &'static str,
) -> Result<(), ApiError> {
    let key = id.to_owned();
    let notice = store
        .run(move |s| s.native_prompt(&key, now_ms(), expires, status))
        .await?;
    store.desktop_notice(&notice);
    let frame: axum::extract::ws::Utf8Bytes = json!({"type":"notification","notification":notice})
        .to_string()
        .into();
    let _ = store.workbench.send(Arc::new(crate::codex::Update {
        task_id: notice.task_id,
        summary: true,
        summary_frame: Some(frame.clone()),
        frame,
    }));
    Ok(())
}

pub(crate) async fn wait(
    State(hooks): State<Hooks>,
    Json(input): Json<Native>,
) -> Result<Json<Value>, ApiError> {
    if !matches!(input.provider.as_str(), "claude" | "gemini")
        || !input.tool_input.is_object()
        || input.tool_input.to_string().len() > 8192
        || input.cwd.len() > 2048
        || [&input.session_id, &input.tool_name]
            .iter()
            .any(|s| s.is_empty() || s.len() > 256 || s.chars().any(char::is_control))
    {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_prompt",
            "Invalid tool request",
        ));
    }
    let store = hooks.store;
    let id = format!("permission:{}", identity::secret(16)?);
    let expires = now_ms() + 90000;
    let (reply, mut receiver) = oneshot::channel();
    {
        let mut live = store.prompts.live.lock().unwrap();
        if live.len() >= 8 {
            return Err(ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "prompt_busy",
                "Too many pending prompts",
            ));
        }
        live.insert(id.clone(),Pending{expires,reply,details:json!({"provider":input.provider,"session_id":input.session_id,"tool":input.tool_name,"input":input.tool_input,"cwd":input.cwd,"expires_at_ms":expires})});
    }
    // The independent deadline also releases the slot if the local CLI disconnects.
    let (mut tx, rx) = oneshot::channel();
    tokio::spawn(async move {
        let mut shutdown = store.shutdown.subscribe();
        let result = if publish(&store, &id, expires, "open").await.is_ok() {
            tokio::select! {
                decision=&mut receiver=>decision.ok(),
                _=tx.closed()=>None,
                _=tokio::time::sleep(Duration::from_millis((expires-now_ms()).max(0) as u64))=>None,
                _=shutdown.changed()=>None,
            }
        } else {
            None
        };
        store.prompts.live.lock().unwrap().remove(&id);
        let _ = tx.send(result);
        let status = if result.is_some() {
            "resolved"
        } else {
            "obsolete"
        };
        if let Err(err) = publish(&store, &id, expires, status).await {
            eprintln!("Permission close: {err}")
        }
    });
    let decision = rx.await.map_err(|_| stale())?;
    Ok(Json(json!({"allow":decision})))
}

pub(crate) async fn current(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let prompts = state.store.prompts.live.lock().unwrap();
    let p = prompts
        .get(&id)
        .filter(|p| !p.reply.is_closed() && p.expires > now_ms())
        .ok_or_else(stale)?;
    Ok(Json(p.details.clone()))
}
pub(crate) async fn decide(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Json(input): Json<Decision>,
) -> Result<Json<Value>, ApiError> {
    if !(16..=128).contains(&input.command_id.len())
        || !input.command_id.bytes().all(|b| b.is_ascii_graphic())
    {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_command_id",
            "Invalid command ID",
        ));
    }
    let mut receipts = state.store.prompts.receipts.lock().unwrap();
    let result =
        Json(json!({"status":"accepted","command_id":input.command_id,"native_confirmed":false}));
    if let Some((key, previous)) = receipts
        .iter()
        .find(|(_, d)| d.command_id == input.command_id)
    {
        return if *key == id && *previous == input {
            Ok(result)
        } else {
            Err(stale())
        };
    }
    let mut live = state.store.prompts.live.lock().unwrap();
    let prompt = live.remove(&id).ok_or_else(stale)?;
    if prompt.expires <= now_ms() || prompt.reply.send(input.allow).is_err() {
        return Err(stale());
    }
    if receipts.len() == 256 {
        receipts.pop_front();
    }
    receipts.push_back((id, input));
    Ok(result)
}
