use crate::{ApiError, AppState};
use axum::{
    extract::{
        State, WebSocketUpgrade,
        ws::{Message, Utf8Bytes, WebSocket},
    },
    http::{
        HeaderMap, StatusCode, Uri,
        header::{HOST, ORIGIN},
    },
    response::Response,
};
use rove_core::{PROTOCOL_MAJOR, Session};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{collections::HashMap, sync::Mutex, time::Duration};
use tokio::{
    sync::{OwnedSemaphorePermit, broadcast},
    time::{Instant, interval, timeout},
};

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const HEARTBEAT: Duration = Duration::from_secs(15);
const MAX_SNAPSHOT_BYTES: usize = 512 * 1024;

// Unauthenticated sockets share a short handshake budget. After authentication
// a terminal or workbench consumes capacity only from the same pairing.
pub(crate) const STREAMS_PER_DEVICE: usize = 8;
pub(crate) const HANDSHAKES: usize = 8;
#[derive(Clone, Default)]
pub(crate) struct Streams(std::sync::Arc<Mutex<HashMap<Option<String>, usize>>>);

pub(crate) struct Subscription(Streams, Option<String>);

impl Streams {
    pub(crate) fn reserve(&self, device: &Option<String>) -> Option<Subscription> {
        let mut counts = self.0.lock().ok()?;
        let n = counts.entry(device.clone()).or_default();
        if *n >= STREAMS_PER_DEVICE {
            return None;
        }
        *n += 1;
        Some(Subscription(self.clone(), device.clone()))
    }
}

impl Drop for Subscription {
    fn drop(&mut self) {
        let Subscription(streams, id) = self;
        if let Ok(mut counts) = streams.0.lock()
            && let Some(n) = counts.get_mut(id)
        {
            *n -= 1;
            if *n == 0 {
                counts.remove(id);
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum ClientMessage {
    Authenticate {
        token: String,
    },
    Subscribe {
        protocol_major: u32,
        session_id: String,
        runtime_epoch: Option<String>,
        after: Option<String>,
    },
}

pub(crate) async fn upgrade(
    State(state): State<AppState>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    upgrade_mode(state, headers, ws, false)
}

pub(crate) async fn upgrade_workbench(
    State(state): State<AppState>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    upgrade_mode(state, headers, ws, true)
}

fn upgrade_mode(
    state: AppState,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
    managed: bool,
) -> Result<Response, ApiError> {
    check_origin(&headers)?;
    if *state.store.shutdown.borrow() {
        return Err(ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "shutting_down",
            "Service is shutting down",
        ));
    }
    let permit = state
        .handshakes
        .clone()
        .try_acquire_owned()
        .map_err(|_| {
            ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "overloaded",
                "Too many pending WebSocket handshakes",
            )
        })?;
    Ok(ws
        .max_message_size(4096)
        .max_frame_size(4096)
        .on_upgrade(move |socket| serve(socket, state, permit, managed)))
}
pub(crate) fn check_origin(headers: &HeaderMap) -> Result<(), ApiError> {
    if let Some(origin) = headers.get(ORIGIN) {
        let origin = origin
            .to_str()
            .ok()
            .and_then(|value| value.parse::<Uri>().ok());
        let host = headers.get(HOST).and_then(|value| value.to_str().ok());
        let same_origin = origin.as_ref().is_some_and(|origin| {
            matches!(origin.scheme_str(), Some("http" | "https"))
                && origin
                    .authority()
                    .zip(host)
                    .is_some_and(|(authority, host)| authority.as_str().eq_ignore_ascii_case(host))
        });
        if !same_origin {
            return Err(ApiError::new(
                StatusCode::FORBIDDEN,
                "invalid_origin",
                "Use a same-origin client",
            ));
        }
    }
    Ok(())
}

async fn send(socket: &mut WebSocket, value: &Value) -> Result<(), ()> {
    send_text(socket, value.to_string()).await
}

async fn send_text(socket: &mut WebSocket, text: impl Into<Utf8Bytes>) -> Result<(), ()> {
    let text = text.into();
    if text.len() > MAX_SNAPSHOT_BYTES {
        let _ = timeout(WRITE_TIMEOUT, socket.send(Message::Text(
            "{\"type\":\"error\",\"code\":\"payload_too_large\",\"message\":\"Snapshot exceeds 512 KiB\"}".into(),
        ))).await;
        return Err(());
    }
    timeout(WRITE_TIMEOUT, socket.send(Message::Text(text)))
        .await
        .map_err(|_| ())?
        .map_err(|_| ())
}

async fn error(socket: &mut WebSocket, code: &str, message: &str) {
    let _ = send(
        socket,
        &json!({"type": "error", "code": code, "message": message}),
    )
    .await;
}

async fn command(socket: &mut WebSocket) -> Result<ClientMessage, ()> {
    timeout(HANDSHAKE_TIMEOUT, async {
        loop {
            match socket.recv().await {
                Some(Ok(Message::Text(text))) => {
                    return serde_json::from_str(&text).map_err(|_| ());
                }
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                _ => return Err(()),
            }
        }
    })
    .await
    .map_err(|_| ())?
}

async fn serve(
    mut socket: WebSocket,
    state: AppState,
    permit: OwnedSemaphorePermit,
    managed: bool,
) {
    let mut shutdown = state.store.shutdown.subscribe();
    if *shutdown.borrow() {
        return;
    }
    tokio::select! {
        _ = shutdown.changed() => {},
        _ = serve_authenticated(&mut socket, &state, managed, permit) => {},
    }
    let _ = timeout(WRITE_TIMEOUT, socket.send(Message::Close(None))).await;
}

async fn serve_authenticated(
    socket: &mut WebSocket,
    state: &AppState,
    managed: bool,
    permit: OwnedSemaphorePermit,
) {
    let mut revocations = state.identity.revocations.subscribe();
    let Ok(ClientMessage::Authenticate { token }) = command(socket).await else {
        error(socket, "unauthorized", "Authenticate within 5 seconds").await;
        return;
    };
    let principal = match state.identity.authenticate(&token).await {
        Ok(principal) => principal,
        Err(_) => {
            error(
                socket,
                "unauthorized",
                "Valid device authorization is required",
            )
            .await;
            return;
        }
    };
    let Some(_subscription) = state.streams.reserve(&principal.id) else {
        error(socket, "overloaded", "Too many streams for this device").await;
        return;
    };
    drop(permit);
    if send(
        socket,
        &json!({"type": "authenticated", "protocol_major": PROTOCOL_MAJOR,"scope":principal.scope}),
    )
    .await
    .is_err()
    {
        return;
    }
    tokio::select! {
        _ = async {loop {if revocations.changed().await.is_err() || !state.identity.active(&principal).await {return;}}}=>{},
        _ = serve_subscription(socket,state,managed)=>{},
    }
}

async fn serve_subscription(socket: &mut WebSocket, state: &AppState, managed: bool) {
    if managed {
        serve_workbench(socket, state).await;
        return;
    }
    let Ok(ClientMessage::Subscribe {
        protocol_major,
        session_id,
        runtime_epoch,
        after,
    }) = command(socket).await
    else {
        error(
            socket,
            "invalid_input",
            "Send one session subscription within 5 seconds",
        )
        .await;
        return;
    };
    if protocol_major != PROTOCOL_MAJOR {
        error(
            socket,
            "incompatible_protocol",
            "Protocol major version is incompatible",
        )
        .await;
        return;
    }
    let after = match after {
        Some(value) => match value.parse::<u64>() {
            Ok(value) if runtime_epoch.is_some() => Some(value),
            _ => {
                error(
                    socket,
                    "invalid_cursor",
                    "A decimal cursor requires its runtime epoch",
                )
                .await;
                return;
            }
        },
        None => None,
    };
    let (session, mut updates) = match state.store.subscribe(session_id.clone()).await {
        Ok(subscription) => subscription,
        Err(failure) => {
            error(socket, failure.body.code, &failure.body.message).await;
            return;
        }
    };
    if runtime_epoch
        .as_ref()
        .is_some_and(|epoch| epoch != &session.runtime_epoch)
    {
        error(
            socket,
            "stale_runtime",
            "Execution changed; request a new snapshot",
        )
        .await;
        return;
    }
    if after.is_some_and(|after| after > session.last_seq) {
        error(
            socket,
            "invalid_cursor",
            "Cursor is ahead of authoritative history",
        )
        .await;
        return;
    }
    if initial_state(socket, state, &session, after).await.is_err() {
        return;
    }
    let mut heartbeat = interval(HEARTBEAT);
    let mut last_seen = Instant::now();
    loop {
        tokio::select! {
            update = updates.recv() => match update {
                Ok(update) if update.session_id == session_id => {
                    if send_text(socket, update.frame.clone()).await.is_err() { return; }
                }
                Ok(_) => {},
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    let _ = send(socket, &json!({"type": "resync_required", "code": "slow_consumer"})).await;
                    return;
                }
                Err(broadcast::error::RecvError::Closed) => return,
            },
            incoming = socket.recv() => match incoming {
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => last_seen = Instant::now(),
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => return,
                _ => {
                    error(socket, "invalid_input", "Open a new stream to change subscriptions").await;
                    return;
                }
            },
            _ = heartbeat.tick() => {
                if last_seen.elapsed() >= HEARTBEAT * 3 { return; }
                if timeout(WRITE_TIMEOUT, socket.send(Message::Ping(Vec::new().into()))).await
                    .map_or(true, |result| result.is_err()) { return; }
            },
        }
    }
}

async fn serve_workbench(socket: &mut WebSocket, state: &AppState) {
    let Ok(ClientMessage::Subscribe {
        protocol_major,
        session_id,
        runtime_epoch,
        after,
    }) = command(socket).await
    else {
        error(socket, "invalid_input", "Choose one task subscription").await;
        return;
    };
    if protocol_major != PROTOCOL_MAJOR || after.is_some() {
        error(
            socket,
            "invalid_input",
            "Managed tasks reconnect with a bounded current snapshot",
        )
        .await;
        return;
    }
    let engine = match crate::codex::routes::engine(state) {
        Ok(engine) => engine,
        Err(failure) => {
            error(socket, failure.body.code, &failure.body.message).await;
            return;
        }
    };
    let (snapshot, mut updates, cursor) = if session_id == "*" {
        match engine.overview().await {
            Ok((overview, updates)) => (overview.to_string(), updates, 0),
            Err(failure) => {
                error(socket, "task_unavailable", &failure.to_string()).await;
                return;
            }
        }
    } else {
        let (task, updates) = match engine.subscribe(session_id.clone()).await {
            Ok(subscription) => subscription,
            Err(failure) => {
                error(socket, "task_unavailable", &failure.to_string()).await;
                return;
            }
        };
        if runtime_epoch.is_some_and(|epoch| epoch != task.runtime_epoch) {
            error(
                socket,
                "stale_runtime",
                "Task execution changed; refresh its current snapshot",
            )
            .await;
            return;
        }
        let cursor = task.cursor;
        (
            json!({"type":"task_snapshot","task":task}).to_string(),
            updates,
            cursor,
        )
    };
    if snapshot.len() > 2 * 1024 * 1024 {
        error(socket, "payload_too_large", "Task snapshot exceeds 2 MiB").await;
        return;
    }
    if timeout(WRITE_TIMEOUT, socket.send(Message::Text(snapshot.into())))
        .await
        .map_or(true, |result| result.is_err())
    {
        return;
    }
    if send(
        socket,
        &json!({"type":"caught_up","cursor":cursor.to_string()}),
    )
    .await
    .is_err()
    {
        return;
    }
    let mut heartbeat = interval(HEARTBEAT);
    let mut last_seen = Instant::now();
    loop {
        tokio::select! {
            update=updates.recv()=>match update {
                Ok(update)=>{
                    let frame=if update.task_id==session_id {Some(update.frame.clone())} else if update.summary {update.summary_frame.clone()} else {None};
                    if let Some(frame)=frame { if send_text(socket,frame).await.is_err() {return;} }
                }
                Err(broadcast::error::RecvError::Lagged(_))=>{let _=send(socket,&json!({"type":"resync_required","code":"slow_consumer"})).await;return;}
                Err(broadcast::error::RecvError::Closed)=>return,
            },
            incoming=socket.recv()=>match incoming {
                Some(Ok(Message::Ping(_) | Message::Pong(_)))=>last_seen=Instant::now(),
                _=>return,
            },
            _=heartbeat.tick()=>{
                if last_seen.elapsed() >= HEARTBEAT*3 {return;}
                if timeout(WRITE_TIMEOUT,socket.send(Message::Ping(Vec::new().into()))).await.map_or(true,|result|result.is_err()) {return;}
            }
        }
    }
}

async fn initial_state(
    socket: &mut WebSocket,
    state: &AppState,
    session: &Session,
    after: Option<u64>,
) -> Result<(), ()> {
    if let Some(mut cursor) = after {
        while cursor < session.last_seq {
            let id = session.id.clone();
            let items = match state
                .store
                .run(move |store| store.events(&id, cursor, 64))
                .await
            {
                Ok(items) => items
                    .into_iter()
                    .take_while(|event| event.sequence <= session.last_seq)
                    .collect::<Vec<_>>(),
                Err(failure) => {
                    error(socket, failure.body.code, &failure.body.message).await;
                    return Err(());
                }
            };
            if items
                .first()
                .is_none_or(|event| event.sequence != cursor + 1)
                || items
                    .windows(2)
                    .any(|pair| pair[1].sequence != pair[0].sequence + 1)
            {
                let _ = send(
                    socket,
                    &json!({"type": "resync_required", "code": "cursor_expired"}),
                )
                .await;
                return Err(());
            }
            cursor = items.last().ok_or(())?.sequence;
            send(
                socket,
                &json!({"type": "events", "items": items, "next_cursor": cursor.to_string()}),
            )
            .await?;
        }
    } else {
        send(socket, &json!({"type": "snapshot", "session": session})).await?;
    }
    send(
        socket,
        &json!({"type": "caught_up", "cursor": session.last_seq.to_string()}),
    )
    .await
}

#[cfg(test)]
mod tests;
