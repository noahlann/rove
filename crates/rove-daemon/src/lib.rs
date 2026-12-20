use axum::{
    Json, Router,
    extract::{
        DefaultBodyLimit, Path, Query, Request, State,
        rejection::{JsonRejection, QueryRejection},
    },
    http::{HeaderValue, StatusCode, header::AUTHORIZATION},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use rove_core::{DecisionCommand, DomainError};
use rove_store::StoreError;
use serde::{Deserialize, Serialize};
use std::{
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::sync::Semaphore;

const REQUEST_CONCURRENCY: usize = 64;
mod codex;
mod files;
mod hooks;
mod permissions;
mod push;
pub use push::start_push;
mod identity;
mod operations;
mod stream;
mod terminal;
mod voice;
mod web;
mod windows_notify;
pub use windows_notify::start_windows_notify;
mod worker;
pub use codex::CodexHandle;
pub use hooks::start_hooks;
pub use operations::start_maintenance;
pub use worker::StoreHandle;

#[derive(Clone)]
struct AppState {
    terminals: terminal::Terminals,
    files: files::Files,
    store: StoreHandle,
    identity: identity::Identity,
    permits: Arc<Semaphore>,
    handshakes: Arc<Semaphore>,
    streams: stream::Streams,
    voice: Arc<voice::Voice>,
    codex: Option<CodexHandle>,
}

pub fn app(store: StoreHandle, token: &str) -> anyhow::Result<Router> {
    app_with_codex(store, token, None)
}

pub fn app_with_codex(
    store: StoreHandle,
    token: &str,
    codex: Option<CodexHandle>,
) -> anyhow::Result<Router> {
    anyhow::ensure!(
        (16..=1024).contains(&token.len()),
        "ROVE_TOKEN must contain 16 to 1024 bytes"
    );
    HeaderValue::from_str(&format!("Bearer {token}"))?;
    let state = AppState {
        terminals: terminal::Terminals::new(store.clone()),
        files: files::Files::new((*store.root).clone()),
        identity: identity::Identity::new(store.clone(), token),
        store,
        permits: Arc::new(Semaphore::new(REQUEST_CONCURRENCY)),
        handshakes: Arc::new(Semaphore::new(stream::HANDSHAKES)),
        streams: stream::Streams::default(),
        voice: Arc::new(voice::Voice::from_env()),
        codex,
    };
    let private = Router::new()
        .route("/v1/voice", get(voice::capabilities))
        .route("/v1/voice/transcribe", post(voice::transcribe))
        .route("/v1/observations", get(hooks::list))
        .route(
            "/v1/permissions/{id}",
            get(permissions::current).post(permissions::decide),
        )
        .route("/v1/diagnostics", get(operations::diagnostics))
        .route("/v1/audit", get(operations::audits))
        .route("/v1/terminals", get(terminal::list).post(terminal::create))
        .route("/v1/terminals/{id}/lease", post(terminal::lease))
        .route("/v1/terminals/{id}/forget", post(terminal::forget))
        .route("/v1/terminals/{id}/actions/{kind}", post(terminal::operate))
        .route("/v1/tasks/{id}/files", get(files::browse))
        .route("/v1/tasks/{id}/preview", get(files::preview))
        .route("/v1/tasks/{id}/media", get(files::media))
        .route("/v1/tasks/{id}/artifacts", get(files::list))
        .route("/v1/tasks/{id}/artifacts/export", post(files::export))
        .route("/v1/tasks/{id}/uploads", post(files::start))
        .route("/v1/files/{id}", get(files::status))
        .route("/v1/files/{id}/content", get(files::content))
        .route("/v1/files/{id}/cancel", post(files::cancel))
        .route(
            "/v1/files/{id}/chunks",
            axum::routing::put(files::chunk).layer(DefaultBodyLimit::max(65536)),
        )
        .route("/v1/identity", get(identity::current))
        .route("/v1/pairing/tickets", post(identity::ticket))
        .route("/v1/devices", get(identity::devices))
        .route("/v1/devices/{id}/revoke", post(identity::revoke))
        .route("/v1/notifications", get(identity::notices))
        .route(
            "/v1/notifications/read-all",
            post(identity::read_all_notices),
        )
        .route(
            "/v1/notifications/read-session",
            post(identity::read_session),
        )
        .route("/v1/notifications/clear", post(identity::clear_notices))
        .route("/v1/notifications/{id}", get(push::notice))
        .route("/v1/push/route/{route}", get(push::resolve))
        .route("/v1/push/device", get(push::status).post(push::register))
        .route("/v1/push/test-requests", get(push::test_requests))
        .route("/v1/notifications/{id}/read", post(identity::read_notice))
        .route(
            "/v1/settings",
            get(identity::settings).post(identity::save_settings),
        )
        .route("/v1/sessions", get(list_sessions))
        .route("/v1/sessions/{id}", get(session))
        .route("/v1/sessions/{id}/events", get(events))
        .route("/v1/sessions/{id}/decisions", post(decide))
        .route("/v1/workbench", get(codex::routes::list))
        .route("/v1/workbench/history", get(codex::routes::history))
        .route("/v1/workbench/catalog", get(codex::routes::catalog))
        .route("/v1/workbench/attention", get(codex::routes::attention))
        .route("/v1/workspaces", post(codex::routes::workspace))
        .route("/v1/workspaces/directories", get(files::directories))
        .route("/v1/commands/{id}", get(codex::routes::receipt))
        .route("/v1/tasks", post(codex::routes::create))
        .route("/v1/tasks/{id}", get(codex::routes::task))
        .route("/v1/tasks/{id}/turns", get(codex::routes::turns))
        .route("/v1/tasks/{id}/history", get(codex::routes::history_items))
        .route("/v1/tasks/{id}/resume", post(codex::routes::resume))
        .route(
            "/v1/tasks/{id}/manage/{operation}",
            post(codex::routes::manage),
        )
        .route("/v1/tasks/{id}/messages", post(codex::routes::message))
        .route("/v1/tasks/{id}/interrupt", post(codex::routes::interrupt))
        .route(
            "/v1/tasks/{id}/requests/{request}/decisions",
            post(codex::routes::decide),
        )
        .layer(DefaultBodyLimit::max(16 * 1024))
        .route_layer(middleware::from_fn_with_state(state.clone(), authorize))
        .with_state(state.clone());
    Ok(Router::new()
        .route("/v1/terminals/{id}/events",get(terminal::upgrade))
        .route("/v1/pairing/exchange",post(identity::exchange))
        .layer(DefaultBodyLimit::max(16*1024))
        .route("/v1/events", get(stream::upgrade))
        .route("/v1/workbench/events", get(stream::upgrade_workbench))
        .with_state(state)
        .route("/health", get(|| async { Json(serde_json::json!({ "service": "rove", "version": env!("CARGO_PKG_VERSION"), "protocol_major": rove_core::PROTOCOL_MAJOR })) }))
        .merge(private)
        .merge(web::routes()))
}

async fn authorize(State(state): State<AppState>, mut request: Request, next: Next) -> Response {
    if *state.store.shutdown.borrow() {
        return ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "shutting_down",
            "Service is shutting down",
        )
        .into_response();
    }
    let Ok(_permit) = state.permits.clone().try_acquire_owned() else {
        return ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "overloaded",
            "Too many concurrent requests",
        )
        .into_response();
    };
    let token = request
        .headers()
        .get(AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .unwrap_or("");
    let principal = match state.identity.authenticate(token).await {
        Ok(principal) => principal,
        Err(error) => return error.into_response(),
    };
    let path = request.uri().path();
    let read_action = request.method() == axum::http::Method::GET
        || request.method() == axum::http::Method::HEAD
        || path == "/v1/push/device"
        || path == "/v1/notifications/read-all"
        || path == "/v1/notifications/read-session"
        || (path.starts_with("/v1/notifications/") && path.ends_with("/read"));
    if !read_action && !principal.control() {
        return ApiError::new(
            StatusCode::FORBIDDEN,
            "read_only",
            "This device can view sessions but cannot control execution",
        )
        .into_response();
    }
    let audit = if !read_action && !path.ends_with("/chunks") {
        let actor = principal
            .id
            .clone()
            .unwrap_or_else(|| "administrator".into());
        let method = request.method().to_string();
        let target = path.chars().take(2048).collect::<String>();
        let command = request
            .headers()
            .get("x-rove-command")
            .and_then(|value| value.to_str().ok())
            .filter(|value| value.len() <= 128)
            .map(str::to_owned);
        match state
            .store
            .run(move |store| {
                store.begin_audit(&actor, &method, &target, command.as_deref(), now_ms())
            })
            .await
        {
            Ok(id) => Some(id),
            Err(error) => return error.into_response(),
        }
    } else {
        None
    };
    request.extensions_mut().insert(principal);
    let response = next.run(request).await;
    if let Some(id) = audit {
        let status = response.status().as_u16();
        if let Err(error) = state
            .store
            .run(move |store| store.finish_audit(id, status))
            .await
        {
            eprintln!("Rove audit outcome is unknown: {error}");
        }
    }
    response
}

#[derive(Deserialize)]
struct Page {
    limit: Option<usize>,
}
#[derive(Deserialize)]
struct EventPage {
    after: Option<u64>,
    limit: Option<usize>,
}

async fn list_sessions(
    State(state): State<AppState>,
    page: Result<Query<Page>, QueryRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let Query(page) = page.map_err(ApiError::from)?;
    let sessions = state
        .store
        .run(move |store| store.sessions(page.limit.unwrap_or(50)))
        .await?;
    Ok(Json(serde_json::json!({ "items": sessions })))
}

async fn session(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<rove_core::Session>, ApiError> {
    Ok(Json(
        state.store.run(move |store| store.session(&id)).await?,
    ))
}

async fn events(
    State(state): State<AppState>,
    Path(id): Path<String>,
    page: Result<Query<EventPage>, QueryRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let Query(page) = page.map_err(ApiError::from)?;
    let after = page.after.unwrap_or(0);
    let events = state
        .store
        .run(move |store| store.events(&id, after, page.limit.unwrap_or(100)))
        .await?;
    let next = events.last().map_or(after, |event| event.sequence);
    Ok(Json(
        serde_json::json!({ "items": events, "next_cursor": next.to_string() }),
    ))
}

async fn decide(
    State(state): State<AppState>,
    Path(id): Path<String>,
    payload: Result<Json<DecisionCommand>, JsonRejection>,
) -> Result<(StatusCode, Json<rove_store::DecisionReceipt>), ApiError> {
    let Json(command) = payload.map_err(|error| {
        ApiError::new(
            error.status(),
            if error.status() == StatusCode::PAYLOAD_TOO_LARGE {
                "payload_too_large"
            } else {
                "invalid_input"
            },
            "Decision must be a valid JSON command within 16 KiB",
        )
    })?;
    let receipt = state.store.decide(id, command).await?;
    Ok((StatusCode::ACCEPTED, Json(receipt)))
}

#[derive(Debug)]
pub struct ApiError {
    status: StatusCode,
    body: ErrorBody,
}
impl std::fmt::Display for ApiError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.body.code, self.body.message)
    }
}
impl std::error::Error for ApiError {}
#[derive(Debug, Serialize)]
struct ErrorBody {
    code: &'static str,
    message: String,
}

impl ApiError {
    fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            body: ErrorBody {
                code,
                message: message.into(),
            },
        }
    }
}
impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.status, Json(self.body)).into_response()
    }
}
impl From<QueryRejection> for ApiError {
    fn from(_: QueryRejection) -> Self {
        Self::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            "Cursor and page limit must be non-negative integers",
        )
    }
}
impl From<StoreError> for ApiError {
    fn from(error: StoreError) -> Self {
        let (status, code) = match &error {
            StoreError::NotFound => (StatusCode::NOT_FOUND, "session_not_found"),
            StoreError::CommandConflict => (StatusCode::CONFLICT, "command_conflict"),
            StoreError::InvalidLimit => (StatusCode::BAD_REQUEST, "invalid_limit"),
            StoreError::Capacity(_) => (StatusCode::SERVICE_UNAVAILABLE, "resource_limit"),
            StoreError::SequenceOverflow => (StatusCode::BAD_REQUEST, "invalid_input"),
            StoreError::Domain(domain) => match domain {
                DomainError::StaleRuntime => (StatusCode::CONFLICT, "stale_runtime"),
                DomainError::StaleRevision => (StatusCode::CONFLICT, "stale_revision"),
                DomainError::AlreadyDecided | DomainError::RequestNotPending => {
                    (StatusCode::CONFLICT, "already_decided")
                }
                DomainError::RequestExpired => (StatusCode::GONE, "request_expired"),
                DomainError::PayloadTooLarge => {
                    (StatusCode::PAYLOAD_TOO_LARGE, "payload_too_large")
                }
                DomainError::Unsupported => (StatusCode::CONFLICT, "unsupported"),
                DomainError::WrongSession
                | DomainError::Gap { .. }
                | DomainError::InvalidDecision
                | DomainError::InvalidCommandId
                | DomainError::InvalidTransition => (StatusCode::BAD_REQUEST, "invalid_input"),
            },
            StoreError::Sql(_) | StoreError::Json(_) | StoreError::NewerSchema(_) => {
                eprintln!("rove store error: {error}");
                return Self::new(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "store_error",
                    "Storage operation failed; inspect the computer diagnostic log",
                );
            }
        };
        Self::new(status, code, error.to_string())
    }
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |duration| {
            duration.as_millis().min(i64::MAX as u128) as i64
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use std::path::PathBuf;
    use tower::ServiceExt;

    async fn test_app() -> Router {
        app(
            StoreHandle::open(PathBuf::from(":memory:"), true)
                .await
                .unwrap(),
            "test-token-1234567890",
        )
        .unwrap()
    }
    fn request(path: &str) -> axum::http::request::Builder {
        Request::builder()
            .uri(path)
            .header(AUTHORIZATION, "Bearer test-token-1234567890")
    }

    #[tokio::test]
    async fn paired_control_browses_unregistered_directories_without_admin() {
        let root = tempfile::tempdir().unwrap();
        std::fs::create_dir(root.path().join("project")).unwrap();
        std::fs::write(root.path().join("file"), "not a directory").unwrap();
        let store = StoreHandle::open(PathBuf::from(":memory:"), true)
            .await
            .unwrap();
        store
            .run(|store| {
                for scope in ["control", "read"] {
                    store.create_ticket(scope, scope, 100, 1)?;
                    let token = identity::hash(&format!("paired-device-{scope}"));
                    store.exchange_ticket(scope, &token, scope, scope, 2)?;
                }
                Ok(())
            })
            .await
            .unwrap();
        let app = app(store, "test-token-1234567890").unwrap();
        let path = root.path().strip_prefix("/").unwrap().to_str().unwrap();
        for (scope, expected) in [("control", StatusCode::OK), ("read", StatusCode::FORBIDDEN)] {
            let req = Request::builder()
                .uri(format!("/v1/workspaces/directories?path={path}"))
                .header(AUTHORIZATION, format!("Bearer paired-device-{scope}"))
                .body(Body::empty())
                .unwrap();
            let response = app.clone().oneshot(req).await.unwrap();
            assert_eq!(response.status(), expected);
            if expected == StatusCode::OK {
                let body = response.into_body().collect().await.unwrap().to_bytes();
                let page: serde_json::Value = serde_json::from_slice(&body).unwrap();
                assert_eq!(page["items"], serde_json::json!([{"name":"project"}]));
            }
        }
    }

    #[tokio::test]
    async fn authentication_and_page_limits_are_enforced() {
        let app = test_app().await;
        assert_eq!(
            app.clone()
                .oneshot(
                    Request::builder()
                        .uri("/v1/sessions")
                        .body(Body::empty())
                        .unwrap()
                )
                .await
                .unwrap()
                .status(),
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            app.clone()
                .oneshot(request("/v1/sessions?limit=0").body(Body::empty()).unwrap())
                .await
                .unwrap()
                .status(),
            StatusCode::BAD_REQUEST
        );
        let malformed = app
            .clone()
            .oneshot(
                request("/v1/sessions?limit=wrong")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(malformed.status(), StatusCode::BAD_REQUEST);
        let error: serde_json::Value =
            serde_json::from_slice(&malformed.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(error["code"], "invalid_input");
        let response = app
            .oneshot(request("/v1/sessions").body(Body::empty()).unwrap())
            .await
            .unwrap();
        let json: serde_json::Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(json["items"][0]["agent"], "demo");
        assert!(json["items"][0].get("output").is_none());
    }

    #[tokio::test]
    async fn simultaneous_approvals_have_one_winner_and_original_id_can_retry() {
        let app = test_app().await;
        let body = |id: &str| {
            serde_json::json!({ "command_id": id, "runtime_epoch": "runtime-demo-1", "request_id": "approval-demo-1", "revision": 1, "decision": { "type": "approve" } }).to_string()
        };
        let send = |app: Router, id: &str| {
            app.oneshot(
                request("/v1/sessions/session-demo/decisions")
                    .method("POST")
                    .header("content-type", "application/json")
                    .body(Body::from(body(id)))
                    .unwrap(),
            )
        };
        let (left, right) = tokio::join!(send(app.clone(), "a"), send(app.clone(), "b"));
        let left = left.unwrap();
        let right = right.unwrap();
        let statuses = [left.status(), right.status()];
        assert_eq!(
            statuses
                .iter()
                .filter(|status| **status == StatusCode::ACCEPTED)
                .count(),
            1
        );
        assert_eq!(
            statuses
                .iter()
                .filter(|status| **status == StatusCode::CONFLICT)
                .count(),
            1
        );
        let winner = if left.status() == StatusCode::ACCEPTED {
            "a"
        } else {
            "b"
        };
        assert_eq!(
            send(app, winner).await.unwrap().status(),
            StatusCode::ACCEPTED
        );
    }
}
