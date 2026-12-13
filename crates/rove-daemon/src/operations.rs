use crate::{ApiError, AppState, StoreHandle, identity::Principal, now_ms};
use axum::{
    Extension, Json,
    extract::{Query, State},
    http::StatusCode,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{path::PathBuf, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::Command,
    time::timeout,
};

fn admin(principal: &Principal) -> Result<(), ApiError> {
    if !principal.admin() {
        return Err(ApiError::new(
            StatusCode::FORBIDDEN,
            "administrator_required",
            "Computer administrator access is required",
        ));
    }
    Ok(())
}
#[derive(Deserialize)]
pub(crate) struct Cursor {
    before: Option<i64>,
}
pub(crate) async fn audits(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Query(cursor): Query<Cursor>,
) -> Result<Json<Value>, ApiError> {
    admin(&principal)?;
    let items = state
        .store
        .run(move |store| store.audits(cursor.before.unwrap_or(i64::MAX)))
        .await?;
    let next = if items.len() == 64 {
        items
            .last()
            .and_then(|item| item["sequence"].as_str())
            .map(str::to_owned)
    } else {
        None
    };
    Ok(Json(json!({"items":items,"next_cursor":next})))
}
pub(crate) async fn diagnostics(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
) -> Result<Json<Value>, ApiError> {
    admin(&principal)?;
    let storage = state.store.run(|store| store.operational_status()).await?;
    let engine = if let Some(engine) = &state.codex {
        engine.list().await.ok()
    } else {
        None
    };
    Ok(Json(
        json!({"kind":"rove-local-diagnostics","version":env!("CARGO_PKG_VERSION"),"created_at_ms":now_ms(),"platform":std::env::consts::OS,"storage":storage,"engine":engine,"notification_channel":{"configured":std::env::var_os("ROVE_NOTIFICATION_CONFIG").is_some(),"kind":"webhook","push_kit_configured":state.store.push.is_some(),"push_test":state.store.push.as_ref().map(|k|k.test),"device_delivery_verified":false},"budgets":{"http_concurrency":64,"store_queue":128,"streams":8,"terminal_output_frames":64,"terminal_frame_bytes":8192,"file_chunk_bytes":65536,"file_max_bytes":10485760,"audit_retention_records":10000},"scope":"Current engine summaries and errors, bounded counters; no tokens, prompt bodies or raw terminal input. No automatic upload."}),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DeliveryConfig {
    url: String,
    bearer_token: String,
}
fn delivery_config(path: PathBuf) -> anyhow::Result<DeliveryConfig> {
    let config: DeliveryConfig = private_json(path)?;
    validate_delivery(config)
}
pub(crate) fn private_json<T: serde::de::DeserializeOwned>(path: PathBuf) -> anyhow::Result<T> {
    use std::io::Read;
    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    let file = options.open(path)?;
    let metadata = file.metadata()?;
    anyhow::ensure!(
        metadata.is_file() && metadata.len() <= 8192,
        "Notification config must be a regular file of at most 8 KiB"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        anyhow::ensure!(
            metadata.mode() & 0o077 == 0 && metadata.uid() == unsafe { libc::geteuid() },
            "Notification config must be owned by this user and private (0600)"
        );
    }
    let mut bytes = Vec::new();
    file.take(8193).read_to_end(&mut bytes)?;
    anyhow::ensure!(bytes.len() <= 8192, "Notification file too large");
    Ok(serde_json::from_slice(&bytes)?)
}
fn validate_delivery(config: DeliveryConfig) -> anyhow::Result<DeliveryConfig> {
    let url: axum::http::Uri = config.url.parse()?;
    anyhow::ensure!(
        url.scheme_str() == Some("https")
            || (url.scheme_str() == Some("http")
                && matches!(url.host(), Some("127.0.0.1" | "[::1]" | "localhost"))),
        "Use HTTPS or a local HTTP fixture for notifications"
    );
    anyhow::ensure!(
        url.authority().is_some()
            && !url.authority().unwrap().as_str().contains('@')
            && url.query().is_none()
            && !config.url.contains('#'),
        "Notification endpoint cannot contain credentials, query or fragment"
    );
    anyhow::ensure!(
        (16..=1024).contains(&config.bearer_token.len())
            && config.bearer_token.bytes().all(|b| b.is_ascii_graphic()),
        "Notification bearer token must be 16-1024 printable bytes"
    );
    Ok(config)
}
pub(crate) fn curl_quote(value: &str) -> String {
    value
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('\n', "\\n")
        .replace('\r', "\\r")
}
async fn deliver(config: &DeliveryConfig, payload: &Value) -> Result<u16, String> {
    let key = crate::identity::hash(payload["notification_id"].as_str().unwrap_or_default());
    let settings = format!(
        "url = \"{}\"\nheader = \"Authorization: Bearer {}\"\nheader = \"Content-Type: application/json\"\nheader = \"Idempotency-Key: {key}\"\ndata = \"{}\"\n",
        curl_quote(&config.url),
        curl_quote(&config.bearer_token),
        curl_quote(&payload.to_string())
    );
    post_json(settings).await.map(|v| v.0)
}
pub(crate) async fn post_json(settings: String) -> Result<(u16, Vec<u8>), String> {
    let mut child = Command::new("curl")
        .args([
            "--disable",
            "--config",
            "-",
            "--silent",
            "--show-error",
            "--max-time",
            "8",
            "--max-filesize",
            "16384",
            "--write-out",
            "%{http_code}",
            "--proto",
            "=https,http",
        ])
        .env_remove("ROVE_TOKEN")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| e.to_string())?;
    timeout(Duration::from_secs(9), async {
        let mut input = child.stdin.take().ok_or("Missing notification stdin")?;
        input
            .write_all(settings.as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        input.shutdown().await.map_err(|e| e.to_string())?;
        drop(input);
        let mut stdout = child
            .stdout
            .take()
            .ok_or("Missing notification stdout")?
            .take(16388);
        let mut stderr = child
            .stderr
            .take()
            .ok_or("Missing notification stderr")?
            .take(2048);
        let mut out = Vec::new();
        let mut err = Vec::new();
        let (a, b) = tokio::join!(stdout.read_to_end(&mut out), stderr.read_to_end(&mut err));
        a.map_err(|e| e.to_string())?;
        b.map_err(|e| e.to_string())?;
        let status = child.wait().await.map_err(|e| e.to_string())?;
        if !status.success() {
            return Err(String::from_utf8_lossy(&err).into_owned());
        }
        if !(3..=16387).contains(&out.len()) {
            return Err("Invalid provider response".into());
        }
        let code = String::from_utf8_lossy(&out[out.len() - 3..])
            .parse::<u16>()
            .map_err(|e| e.to_string())?;
        out.truncate(out.len() - 3);
        Ok((code, out))
    })
    .await
    .map_err(|_| "Notification provider timed out".to_owned())?
}

pub fn start_maintenance(store: StoreHandle) -> anyhow::Result<tokio::task::JoinHandle<()>> {
    let config = std::env::var_os("ROVE_NOTIFICATION_CONFIG")
        .map(PathBuf::from)
        .map(delivery_config)
        .transpose()?;
    let mut shutdown = store.shutdown.subscribe();
    Ok(tokio::spawn(async move {
        let mut ticker = tokio::time::interval(Duration::from_secs(5));
        let mut iteration = 0u64;
        loop {
            tokio::select! { _=shutdown.changed()=>break,_=ticker.tick()=>{} }
            if iteration % 12 == 0 {
                match store.run(|store| store.maintenance_batch(now_ms())).await {
                    Ok(ids) => {
                        for id in ids {
                            if id.len() != 32 || !id.bytes().all(|byte| byte.is_ascii_hexdigit()) {
                                continue;
                            }
                            match tokio::fs::remove_file(store.root.join("artifacts").join(&id))
                                .await
                            {
                                Ok(()) => {
                                    let _ = store
                                        .run(move |store| store.forget_file_tombstone(&id))
                                        .await;
                                }
                                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                                    let _ = store
                                        .run(move |store| store.forget_file_tombstone(&id))
                                        .await;
                                }
                                Err(error) => eprintln!("Rove file maintenance: {error}"),
                            }
                        }
                    }
                    Err(error) => eprintln!("Rove maintenance: {error}"),
                }
            }
            iteration = iteration.wrapping_add(1);
            let Some(config) = config.as_ref() else {
                continue;
            };
            let batch = match store.run(|store| store.delivery_batch(now_ms())).await {
                Ok(batch) => batch,
                Err(error) => {
                    eprintln!("Rove delivery queue: {error}");
                    continue;
                }
            };
            for payload in batch {
                let id = payload["notification_id"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                let key = id.clone();
                let current = store.run(move |store| store.notification(&key)).await;
                if !current.is_ok_and(|notice| {
                    notice.status != "obsolete"
                        && notice.status != "resolved"
                        && notice.created_at_ms + 600000 > now_ms()
                }) {
                    continue;
                }
                let result = tokio::select! {_=shutdown.changed()=>return,result=deliver(config,&payload)=>result};
                let attempt = payload["attempt"].as_i64().unwrap_or(5);
                let (status, error) = match result {
                    Ok(status) => (Some(status), None),
                    Err(error) => (None, Some(error)),
                };
                if let Err(error) = store
                    .run(move |store| {
                        store.finish_delivery(&id, attempt, status, error.as_deref(), now_ms())
                    })
                    .await
                {
                    eprintln!("Rove delivery receipt: {error}");
                }
            }
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Router, routing::post};
    use tokio::sync::mpsc;
    #[tokio::test]
    async fn local_provider_receives_bounded_route_without_credentials_and_acceptance_is_separate()
    {
        let (sender, mut receiver) = mpsc::channel(1);
        let app = Router::new().route(
            "/notify",
            post(
                move |headers: axum::http::HeaderMap, Json(body): Json<Value>| {
                    let sender = sender.clone();
                    async move {
                        assert_eq!(
                            headers["authorization"],
                            "Bearer notification-fixture-token"
                        );
                        assert!(headers.contains_key("idempotency-key"));
                        sender.send(body).await.unwrap();
                        StatusCode::ACCEPTED
                    }
                },
            ),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let config = DeliveryConfig {
            url: format!("http://{address}/notify"),
            bearer_token: "notification-fixture-token".into(),
        };
        let payload = json!({"schema_version":1,"notification_id":"notice","task_id":"task","runtime_epoch":"epoch","kind":"attention"});
        assert_eq!(deliver(&config, &payload).await.unwrap(), 202);
        assert_eq!(receiver.recv().await.unwrap(), payload);
        server.abort();
        let _ = server.await;
    }
}
