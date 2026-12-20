use crate::{ApiError, AppState, StoreHandle, now_ms};
use axum::{
    Extension, Json,
    extract::{Path, Query, State},
    http::StatusCode,
};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::sync::watch;

#[derive(Clone)]
pub(crate) struct Identity {
    admin_hash: String,
    machine_name: Option<String>,
    store: StoreHandle,
    pub revocations: watch::Sender<u64>,
    attempts: Arc<Mutex<(Instant, u32)>>,
}

#[derive(Clone)]
pub(crate) struct Principal {
    pub id: Option<String>,
    pub scope: String,
}
impl Principal {
    pub fn admin(&self) -> bool {
        self.id.is_none()
    }
    pub fn control(&self) -> bool {
        self.admin() || self.scope == "control"
    }
}

pub(crate) fn hash(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}
pub(crate) fn secret(bytes: usize) -> Result<String, ApiError> {
    let mut buffer = vec![0u8; bytes];
    getrandom::fill(&mut buffer).map_err(|error| {
        ApiError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "entropy_unavailable",
            error.to_string(),
        )
    })?;
    Ok(buffer.iter().map(|byte| format!("{byte:02x}")).collect())
}

fn display_name(value: &str) -> Option<String> {
    let name = value.trim();
    (!name.is_empty() && name.len() <= 128 && !name.chars().any(char::is_control))
        .then(|| name.to_owned())
}

impl Identity {
    pub fn new(store: StoreHandle, admin: &str) -> Self {
        let machine_name = std::env::var("ROVE_MACHINE_NAME")
            .ok()
            .and_then(|name| display_name(&name))
            .or_else(|| {
                std::fs::read_to_string("/proc/sys/kernel/hostname")
                    .ok()
                    .and_then(|name| display_name(&name))
            })
            .or_else(|| {
                std::env::var("HOSTNAME")
                    .ok()
                    .and_then(|name| display_name(&name))
            });
        Self {
            store,
            machine_name,
            admin_hash: hash(admin),
            revocations: watch::channel(0).0,
            attempts: Arc::new(Mutex::new((Instant::now(), 0))),
        }
    }
    pub async fn authenticate(&self, token: &str) -> Result<Principal, ApiError> {
        if token.len() > 1024 || token.len() < 16 {
            return Err(unauthorized());
        }
        let digest = hash(token);
        // Comparing fixed-length digests does not expose token prefixes.
        if digest
            .bytes()
            .zip(self.admin_hash.bytes())
            .fold(0u8, |difference, (a, b)| difference | (a ^ b))
            == 0
        {
            return Ok(Principal {
                id: None,
                scope: "admin".into(),
            });
        }
        let device = self
            .store
            .run(move |store| store.device_for_token(&digest))
            .await?;
        device
            .map(|device| Principal {
                id: Some(device.id),
                scope: device.scope,
            })
            .ok_or_else(unauthorized)
    }
    pub async fn active(&self, principal: &Principal) -> bool {
        let Some(id) = principal.id.clone() else {
            return true;
        };
        self.store
            .run(move |store| store.device_active(&id))
            .await
            .unwrap_or(false)
    }
    fn attempt(&self) -> Result<(), ApiError> {
        let mut attempts = self.attempts.lock().map_err(|_| {
            ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "overloaded",
                "Pairing is temporarily unavailable",
            )
        })?;
        if attempts.0.elapsed() > Duration::from_secs(300) {
            *attempts = (Instant::now(), 0);
        }
        if attempts.1 >= 20 {
            return Err(ApiError::new(
                StatusCode::TOO_MANY_REQUESTS,
                "pairing_rate_limit",
                "Too many pairing attempts; retry after five minutes",
            ));
        }
        attempts.1 += 1;
        Ok(())
    }
}
fn unauthorized() -> ApiError {
    ApiError::new(
        StatusCode::UNAUTHORIZED,
        "unauthorized",
        "Valid device authorization is required",
    )
}
pub(crate) fn admin(principal: &Principal) -> Result<(), ApiError> {
    if principal.admin() {
        Ok(())
    } else {
        Err(ApiError::new(
            StatusCode::FORBIDDEN,
            "admin_required",
            "Use the computer administrator connection for this action",
        ))
    }
}

pub(crate) async fn current(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
) -> Result<Json<Value>, ApiError> {
    let candidate = secret(16)?;
    let machine = state
        .store
        .run(move |store| {
            if let Some(id) = store.setting("machine_id")? {
                return Ok(id);
            }
            store.save_setting("machine_id", &candidate)?;
            Ok(candidate)
        })
        .await?;
    Ok(Json(
        json!({"id":principal.id,"machine_id":machine,"machine_name":state.identity.machine_name,
            "scope":principal.scope,"admin":principal.admin(),"control":principal.control()}),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct TicketInput {
    scope: String,
    endpoint: Option<String>,
}

fn pairing_origin(input: &str) -> Option<String> {
    if input.len() > 256 {
        return None;
    }
    let origin = input.strip_suffix('/').unwrap_or(input);
    let (scheme, authority) = origin.split_once("://")?;
    let addr = authority.parse::<axum::http::uri::Authority>().ok()?;
    let host = addr.host();
    if authority.contains('@')
        || host.is_empty()
        || (scheme != "https"
            && !(scheme == "http" && matches!(host, "127.0.0.1" | "[::1]" | "localhost")))
        || (authority.len() > host.len() && !matches!(addr.port_u16(), Some(1..)))
    {
        return None;
    }
    if host.starts_with('[') {
        host.strip_prefix('[')?
            .strip_suffix(']')?
            .parse::<std::net::Ipv6Addr>()
            .ok()?;
    } else if host.split('.').any(|label| {
        label.is_empty()
            || label.len() > 63
            || label.starts_with('-')
            || label.ends_with('-')
            || !label
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-')
    }) {
        return None;
    }
    Some(origin.to_ascii_lowercase())
}

fn qr_rows(invite: &str) -> Result<Vec<String>, ApiError> {
    let code = qrcode::QrCode::new(invite).map_err(|_| {
        ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            "Pairing invitation too long",
        )
    })?;
    Ok((0..code.width())
        .map(|y| {
            (0..code.width())
                .map(|x| {
                    if code[(x, y)] == qrcode::Color::Dark {
                        '1'
                    } else {
                        '0'
                    }
                })
                .collect()
        })
        .collect())
}

pub(crate) async fn ticket(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Json(input): Json<TicketInput>,
) -> Result<Json<Value>, ApiError> {
    admin(&principal)?;
    if !matches!(input.scope.as_str(), "read" | "control") {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            "Choose read or control scope",
        ));
    }
    let ticket = secret(32)?;
    let digest = hash(&ticket);
    let expires = now_ms() + 300000;
    let scope = input.scope.clone();
    let mut result = json!({"ticket":ticket,"expires_at_ms":expires,"scope":scope});
    if let Some(endpoint) = input.endpoint {
        let endpoint = pairing_origin(&endpoint).ok_or_else(|| {
            ApiError::new(
                StatusCode::BAD_REQUEST,
                "invalid_endpoint",
                "请使用 HTTPS 服务地址，或模拟器回环 HTTP 地址，不含路径或参数",
            )
        })?;
        let invite = json!({"rove_pair":1,"endpoint":endpoint,"ticket":ticket,"scope":scope,"expires_at_ms":expires}).to_string();
        result["qr_rows"] = json!(qr_rows(&invite)?);
        result["invitation"] = Value::String(invite);
    }
    state
        .store
        .run(move |store| store.create_ticket(&digest, &scope, expires, now_ms()))
        .await?;
    Ok(Json(result))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ExchangeInput {
    ticket: String,
    name: String,
    expected_scope: Option<String>,
}
pub(crate) async fn exchange(
    State(state): State<AppState>,
    Json(input): Json<ExchangeInput>,
) -> Result<Json<Value>, ApiError> {
    let _permit = state.permits.clone().try_acquire_owned().map_err(|_| {
        ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "overloaded",
            "Too many concurrent requests",
        )
    })?;
    state.identity.attempt()?;
    if input.ticket.len() != 64 || input.name.trim().is_empty() || input.name.len() > 128 {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            "Enter a pairing ticket and a device name of 1-128 UTF-8 bytes",
        ));
    }
    let token = secret(32)?;
    let token_hash = hash(&token);
    let ticket_hash = hash(&input.ticket);
    let id = secret(16)?;
    let name = input.name.trim().to_owned();
    let device = state
        .store
        .run(move |store| {
            store.exchange_scoped_ticket(
                &ticket_hash,
                &token_hash,
                &id,
                &name,
                now_ms(),
                input.expected_scope.as_deref(),
            )
        })
        .await
        .map_err(|error| {
            if error.status == StatusCode::NOT_FOUND {
                ApiError::new(
                    StatusCode::GONE,
                    "ticket_unavailable",
                    "This pairing ticket is invalid, expired or already used",
                )
            } else {
                error.into()
            }
        })?;
    Ok(Json(json!({"token":token,"device":device})))
}

pub(crate) async fn devices(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Query(query): Query<NoticeQuery>,
) -> Result<Json<Value>, ApiError> {
    admin(&principal)?;
    if query
        .cursor
        .as_ref()
        .is_some_and(|s| s.is_empty() || s.len() > 128)
    {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_cursor",
            "Invalid device cursor",
        ));
    }
    let (items, next) = state
        .store
        .run(move |store| store.devices(query.cursor.as_deref()))
        .await?;
    Ok(Json(json!({"items":items, "next_cursor":next})))
}
pub(crate) async fn revoke(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    admin(&principal)?;
    state
        .store
        .run(move |store| store.revoke_device(&id, now_ms()))
        .await?;
    state
        .identity
        .revocations
        .send_modify(|generation| *generation = generation.wrapping_add(1));
    Ok(Json(json!({"status":"revoked"})))
}

#[derive(Deserialize)]
pub(crate) struct NoticeQuery {
    cursor: Option<String>,
}
pub(crate) async fn notices(
    State(state): State<AppState>,
    Query(query): Query<NoticeQuery>,
) -> Result<Json<Value>, ApiError> {
    let (before, id) = match query.cursor {
        Some(cursor) if cursor.len() <= 2048 => {
            let (time, id) = cursor.split_once('|').ok_or_else(|| {
                ApiError::new(
                    StatusCode::BAD_REQUEST,
                    "invalid_cursor",
                    "Invalid notification cursor",
                )
            })?;
            (
                time.parse::<i64>().map_err(|_| {
                    ApiError::new(
                        StatusCode::BAD_REQUEST,
                        "invalid_cursor",
                        "Invalid notification cursor",
                    )
                })?,
                id.to_owned(),
            )
        }
        None => (i64::MAX, String::new()),
        _ => {
            return Err(ApiError::new(
                StatusCode::BAD_REQUEST,
                "invalid_cursor",
                "Invalid notification cursor",
            ));
        }
    };
    let (items, unread) = state
        .store
        .run(move |store| {
            Ok((
                store.notifications(before, &id)?,
                store.unread_notifications()?,
            ))
        })
        .await?;
    let cursor = items
        .last()
        .filter(|_| items.len() == 64)
        .map(|item| format!("{}|{}", item.created_at_ms, item.id));
    Ok(Json(
        json!({"items":items,"next_cursor":cursor,"unread_count":unread,"channel":"web","background_push":false,"push_kit_configured":state.store.push.is_some()}),
    ))
}
pub(crate) async fn clear_notices(
    State(state): State<AppState>,
    Json(scope): Json<rove_store::NoticeCleanup>,
) -> Result<Json<Value>, ApiError> {
    let (count, unread) = state
        .store
        .run(move |store| {
            Ok((
                store.clear_notifications(scope)?,
                store.unread_notifications()?,
            ))
        })
        .await?;
    Ok(Json(json!({"count":count,"unread_count":unread})))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SessionRead {
    task_id: String,
    runtime_epoch: String,
    through_ms: i64,
}

pub(crate) async fn read_session(
    State(state): State<AppState>,
    Json(input): Json<SessionRead>,
) -> Result<Json<Value>, ApiError> {
    let (count, unread) = state
        .store
        .run(move |store| {
            let count = store.read_session_results(
                &input.task_id,
                &input.runtime_epoch,
                input.through_ms,
                now_ms(),
            )?;
            Ok((count, store.unread_notifications()?))
        })
        .await?;
    Ok(Json(json!({"count":count,"unread_count":unread})))
}

pub(crate) async fn read_all_notices(
    State(state): State<AppState>,
) -> Result<Json<Value>, ApiError> {
    let count = state
        .store
        .run(|store| store.read_all_notifications(now_ms()))
        .await?;
    Ok(Json(json!({"status":"read","count":count})))
}

pub(crate) async fn read_notice(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    state
        .store
        .run(move |store| store.read_notification(&id, now_ms()))
        .await?;
    Ok(Json(json!({"status":"read"})))
}

#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Preferences {
    notify_waiting: bool,
    notify_finished: bool,
    notify_sound: Option<bool>,
}
impl Default for Preferences {
    fn default() -> Self {
        Self {
            notify_waiting: true,
            notify_finished: true,
            notify_sound: Some(true),
        }
    }
}
#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub(crate) enum PreferenceUpdate {
    Alerts(Preferences),
    Sound { notify_sound: bool },
}

fn notification_preferences(saved: Option<String>) -> Preferences {
    let mut preferences = saved
        .and_then(|value| serde_json::from_str::<Preferences>(&value).ok())
        .unwrap_or_default();
    preferences.notify_sound.get_or_insert(true);
    preferences
}

pub(crate) async fn settings(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let saved = state
        .store
        .run(|store| store.setting("notification_preferences"))
        .await?;
    let preferences = notification_preferences(saved);
    Ok(Json(
        json!({"notifications":preferences,"limits":{"task_window":32,"item_window":128,"text_bytes":131072,"history_items":24,"workspaces":16,"device_page":128},"transport":"Use your existing secure network or TLS endpoint","platform":std::env::consts::OS}),
    ))
}
pub(crate) async fn save_settings(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Json(update): Json<PreferenceUpdate>,
) -> Result<Json<Value>, ApiError> {
    admin(&principal)?;
    let sound = state.store.notice_sound.clone();
    let preferences = state
        .store
        .run(move |store| {
            let mut preferences = match update {
                PreferenceUpdate::Alerts(all) => all,
                PreferenceUpdate::Sound { notify_sound } => Preferences {
                    notify_sound: Some(notify_sound),
                    ..notification_preferences(store.setting("notification_preferences")?)
                },
            };
            // Older clients only send the two event switches.
            let enabled = *preferences.notify_sound.get_or_insert(*sound.borrow());
            store.save_setting("notification_preferences", &json!(preferences).to_string())?;
            sound.send_replace(enabled);
            Ok(preferences)
        })
        .await?;
    Ok(Json(json!({"status":"saved","notifications":preferences})))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Router, body::Body, http::Request};
    use http_body_util::BodyExt;
    use tower::ServiceExt;

    const ADMIN: &str = "test-administrator-123456";
    async fn request(
        router: &Router,
        path: &str,
        token: &str,
        body: Option<Value>,
    ) -> (StatusCode, Value) {
        let request = Request::builder()
            .uri(path)
            .method(if body.is_some() { "POST" } else { "GET" })
            .header("authorization", format!("Bearer {token}"))
            .header("content-type", "application/json")
            .body(Body::from(
                body.map(|value| value.to_string()).unwrap_or_default(),
            ))
            .unwrap();
        let response = router.clone().oneshot(request).await.unwrap();
        let status = response.status();
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        (status, serde_json::from_slice(&bytes).unwrap())
    }

    #[test]
    fn machine_label_is_bounded_and_single_line() {
        assert_eq!(display_name(" 工作站\n").as_deref(), Some("工作站"));
        assert_eq!(display_name("  "), None);
        assert_eq!(display_name("x\ny"), None);
        assert_eq!(display_name(&"a".repeat(129)), None);
    }

    #[test]
    fn pairing_accepts_only_bounded_secure_origins() {
        for value in [
            "http://host",
            "https://a@b",
            "https://@host",
            "https://host/a",
            "https://host?x",
            "https://h#",
            "https://a:65536",
            "https://a:0",
            "https://a:bad",
            "https://a:",
            "https://a%2Fb",
            "http://localhost.evil",
        ] {
            assert!(pairing_origin(value).is_none(), "{value}");
        }
        for value in [
            "https://host:8443",
            "http://127.0.0.1:24867",
            "http://[::1]",
            "https://example.org/",
        ] {
            assert!(pairing_origin(value).is_some(), "{value}");
        }
    }

    #[tokio::test]
    async fn sound_defaults_on_and_survives_legacy_updates() {
        let store = StoreHandle::open(":memory:".into(), false).await.unwrap();
        let router = crate::app(store.clone(), ADMIN).unwrap();
        let get = request(&router, "/v1/settings", ADMIN, None).await.1;
        assert_eq!(get["notifications"]["notify_sound"], true);
        for body in [
            json!({"notify_waiting":true,"notify_finished":true,"notify_sound":false}),
            json!({"notify_waiting":false,"notify_finished":true}),
        ] {
            let saved = request(&router, "/v1/settings", ADMIN, Some(body)).await.1;
            assert_eq!(saved["notifications"]["notify_sound"], false);
            assert!(!*store.notice_sound.borrow());
        }
        let get = request(&router, "/v1/settings", ADMIN, None).await.1;
        assert_eq!(get["notifications"]["notify_sound"], false);
        assert_eq!(get["notifications"]["notify_waiting"], false);
        let saved = request(
            &router,
            "/v1/settings",
            ADMIN,
            Some(json!({"notify_sound":true})),
        )
        .await
        .1;
        assert_eq!(
            saved["notifications"],
            json!({
                "notify_waiting":false, "notify_finished":true, "notify_sound":true
            })
        );
        assert!(*store.notice_sound.borrow());
        assert!(
            serde_json::from_value::<PreferenceUpdate>(
                json!({"notify_sound":false,"unexpected":true})
            )
            .is_err()
        );
    }

    #[tokio::test]
    async fn paired_devices_enforce_read_scope_admin_scope_and_revocation() {
        let directory = tempfile::tempdir().unwrap();
        let store = StoreHandle::open(directory.path().join("auth.db"), false)
            .await
            .unwrap();
        let router = crate::app(store, ADMIN).unwrap();
        let (status, ticket) = request(
            &router,
            "/v1/pairing/tickets",
            ADMIN,
            Some(json!({"scope":"read","endpoint":"https://my.host/"})),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let invite: Value = serde_json::from_str(ticket["invitation"].as_str().unwrap()).unwrap();
        assert_eq!(invite["endpoint"], "https://my.host");
        assert_eq!(invite["ticket"], ticket["ticket"]);
        let rows = ticket["qr_rows"].as_array().unwrap();
        assert!(rows.len() >= 21 && rows.iter().all(|r| r.as_str().unwrap().len() == rows.len()));
        let mut input =
            json!({"ticket":ticket["ticket"],"name":"Browser","expected_scope":"control"});
        assert_eq!(
            request(&router, "/v1/pairing/exchange", "", Some(input.clone()))
                .await
                .0,
            StatusCode::GONE
        );
        input["expected_scope"] = json!("read");
        let (status, paired) =
            request(&router, "/v1/pairing/exchange", "", Some(input.clone())).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            request(&router, "/v1/pairing/exchange", "", Some(input))
                .await
                .0,
            StatusCode::GONE
        );
        let token = paired["token"].as_str().unwrap();
        let (status, identity) = request(&router, "/v1/identity", token, None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(identity["control"], false);
        let (_, admin) = request(&router, "/v1/identity", ADMIN, None).await;
        assert!(identity["machine_id"].is_string());
        assert_eq!(identity["machine_id"], admin["machine_id"]);
        assert!(identity.get("machine_name").is_some());
        assert_eq!(identity["machine_name"], admin["machine_name"]);
        assert_eq!(
            request(&router, "/v1/tasks", token, Some(json!({})))
                .await
                .0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            request(&router, "/v1/devices", token, None).await.0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            request(&router, "/v1/push/test-requests", token, None)
                .await
                .0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            request(&router, "/v1/push/test-requests", ADMIN, None)
                .await
                .1,
            json!({"items":[]})
        );
        assert_eq!(
            request(
                &router,
                "/v1/settings",
                token,
                Some(json!({"notify_waiting":false,"notify_finished":false}))
            )
            .await
            .0,
            StatusCode::FORBIDDEN
        );
        let path = format!(
            "/v1/devices/{}/revoke",
            paired["device"]["id"].as_str().unwrap()
        );
        assert_eq!(
            request(&router, &path, ADMIN, Some(json!({}))).await.0,
            StatusCode::OK
        );
        assert_eq!(
            request(&router, "/v1/identity", token, None).await.0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            request(&router, "/v1/identity", ADMIN, None).await.0,
            StatusCode::OK
        );
    }

    #[tokio::test]
    async fn public_pairing_attempts_have_a_shared_bounded_rate() {
        let directory = tempfile::tempdir().unwrap();
        let store = StoreHandle::open(directory.path().join("rate.db"), false)
            .await
            .unwrap();
        let router = crate::app(store, ADMIN).unwrap();
        for _ in 0..20 {
            assert_eq!(
                request(
                    &router,
                    "/v1/pairing/exchange",
                    "",
                    Some(json!({"ticket":"bad","name":"Browser"}))
                )
                .await
                .0,
                StatusCode::BAD_REQUEST
            );
        }
        assert_eq!(
            request(
                &router,
                "/v1/pairing/exchange",
                "",
                Some(json!({"ticket":"bad","name":"Browser"}))
            )
            .await
            .0,
            StatusCode::TOO_MANY_REQUESTS
        );
    }
}
