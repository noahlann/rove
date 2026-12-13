use crate::{ApiError, StoreHandle, now_ms};
use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, State},
    http::StatusCode,
    routing::post,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{path::PathBuf, sync::Arc};
use tokio::sync::Semaphore;

#[derive(Clone)]
pub(crate) struct Hooks {
    pub(crate) store: StoreHandle,
    permits: Arc<Semaphore>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    schema_version: u8,
    provider: String,
    native_session_id: String,
    #[serde(default)]
    runtime_hint: String,
    native_event_id: String,
    kind: String,
    occurred_at_ms: i64,
    context: Value,
}
async fn ingest(
    State(hooks): State<Hooks>,
    Json(input): Json<Input>,
) -> Result<Json<Value>, ApiError> {
    let _permit = hooks.permits.clone().try_acquire_owned().map_err(|_| {
        ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "hook_busy",
            "Hook queue is full; agent execution must continue",
        )
    })?;
    let bounded = |value: &str, max: usize| {
        !value.is_empty() && value.len() <= max && !value.chars().any(char::is_control)
    };
    if input.schema_version != 1
        || !matches!(input.provider.as_str(), "codex" | "claude" | "grok" | "gemini")
        || !bounded(&input.native_session_id, 256)
        || !bounded(&input.native_event_id, 256)
        || input.runtime_hint.len() > 256
        || !matches!(
            input.kind.as_str(),
            "session_start"
                | "permission_requested"
                | "notification"
                | "turn_stopped"
                | "failed"
                | "session_end"
        )
        || !input.context.is_object()
        || input.context.to_string().len() > 8192
        || input.occurred_at_ms <= 0
        || input.occurred_at_ms > now_ms() + 60000
    {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_hook",
            "Use a supported, bounded native observation envelope",
        ));
    }
    let id = crate::identity::hash(&format!("{}:{}", input.provider, input.native_session_id));
    let value = json!({"provider":input.provider,"native_session_id":input.native_session_id,"runtime_hint":input.runtime_hint,"native_event_id":input.native_event_id,"kind":input.kind,"occurred_at_ms":input.occurred_at_ms,"context":input.context});
    let key = id.clone();
    let event = crate::identity::hash(&format!("{}:{}", id, input.native_event_id));
    let saved = hooks
        .store
        .run(move |store| store.save_hook(&key, &event, &value, now_ms()))
        .await?;
    if let Some(n) = saved {
        hooks.store.desktop_notice(&n);
        let frame: axum::extract::ws::Utf8Bytes = json!({"type":"notification","notification":n})
            .to_string()
            .into();
        let _ = hooks.store.workbench.send(Arc::new(crate::codex::Update {
            task_id: n.task_id,
            summary: true,
            summary_frame: Some(frame.clone()),
            frame,
        }));
    }
    Ok(Json(
        json!({"id":id,"mode":"hook_observation","control":false,"decision":null}),
    ))
}
pub(crate) async fn list(State(state): State<crate::AppState>) -> Result<Json<Value>, ApiError> {
    Ok(Json(
        json!({"items":state.store.run(|store|store.hook_sessions()).await?,"mode":"hook_observation","control":false}),
    ))
}
#[cfg(unix)]
pub async fn start_hooks(store: StoreHandle) -> anyhow::Result<tokio::task::JoinHandle<()>> {
    use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
    let path: PathBuf = store.root.join("hook.sock");
    if let Ok(meta) = std::fs::symlink_metadata(&path) {
        anyhow::ensure!(
            meta.file_type().is_socket() && meta.uid() == unsafe { libc::geteuid() },
            "Refusing to replace an unowned hook endpoint"
        );
        anyhow::ensure!(
            tokio::net::UnixStream::connect(&path).await.is_err(),
            "Another Rove hook listener is already active for this database"
        );
        std::fs::remove_file(&path)?;
    }
    let listener = tokio::net::UnixListener::bind(&path)?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    let identity = std::fs::symlink_metadata(&path)?;
    let mut shutdown = store.shutdown.subscribe();
    let router = Router::new()
        .route("/v1/hooks", post(ingest))
        .route("/v1/permissions", post(crate::permissions::wait))
        .layer(DefaultBodyLimit::max(16384))
        .with_state(Hooks {
            store,
            permits: Arc::new(Semaphore::new(8)),
        });
    Ok(tokio::spawn(async move {
        let result = axum::serve(listener, router)
            .with_graceful_shutdown(async move {
                let _ = shutdown.changed().await;
            })
            .await;
        if let Err(error) = result {
            eprintln!("Rove hook listener: {error}");
        }
        if std::fs::symlink_metadata(&path)
            .is_ok_and(|meta| meta.dev() == identity.dev() && meta.ino() == identity.ino())
        {
            let _ = std::fs::remove_file(&path);
        }
    }))
}
#[cfg(not(unix))]
pub async fn start_hooks(_: StoreHandle) -> anyhow::Result<tokio::task::JoinHandle<()>> {
    Ok(tokio::spawn(async {}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        body::{Body, to_bytes},
        http::Request,
    };
    use tower::ServiceExt;
    #[tokio::test]
    async fn observations_deduplicate_ignore_late_events_and_never_become_control_sessions() {
        let store = StoreHandle::open(":memory:".into(), false).await.unwrap();
        let app = Router::new()
            .route("/v1/hooks", post(ingest))
            .with_state(Hooks {
                store: store.clone(),
                permits: Arc::new(Semaphore::new(8)),
            });
        let mut updates = store.workbench.subscribe();
        let payload = json!({"schema_version":1,"provider":"claude","native_session_id":"native-fixture","native_event_id":"event-2","kind":"permission_requested","occurred_at_ms":now_ms(),"context":{"cwd":"/tmp","message":"Need local permission"}});
        for _ in 0..2 {
            let response = app
                .clone()
                .oneshot(
                    Request::post("/v1/hooks")
                        .header("content-type", "application/json")
                        .body(Body::from(payload.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), 200);
            let bytes = to_bytes(response.into_body(), 16384).await.unwrap();
            assert_eq!(
                serde_json::from_slice::<Value>(&bytes).unwrap()["control"],
                false
            );
        }
        let mut late = payload;
        late["native_event_id"] = json!("event-1");
        late["occurred_at_ms"] = json!(999);
        late["kind"] = json!("session_start");
        assert_eq!(
            app.oneshot(
                Request::post("/v1/hooks")
                    .header("content-type", "application/json")
                    .body(Body::from(late.to_string()))
                    .unwrap()
            )
            .await
            .unwrap()
            .status(),
            200
        );
        let rows = store.run(|store| store.hook_sessions()).await.unwrap();
        let frame = updates.try_recv().unwrap();
        assert!(frame.frame.as_str().contains("hook_permission_requested"));
        assert!(updates.try_recv().is_err());
        assert_eq!(
            store
                .run(|s| s.notifications(i64::MAX, ""))
                .await
                .unwrap()
                .len(),
            1
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["kind"], "permission_requested");
        assert!(
            store
                .run(|store| store.managed_tasks())
                .await
                .unwrap()
                .is_empty()
        );
    }
}
