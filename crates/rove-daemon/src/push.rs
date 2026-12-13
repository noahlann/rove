use crate::{
    ApiError, AppState, StoreHandle,
    identity::{Principal, hash},
    now_ms,
    operations::{curl_quote, post_json, private_json},
};
use axum::{
    Extension, Json,
    extract::{Path, State},
    http::StatusCode,
};
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use ring::{aead, rand::SystemRandom, signature};
use rove_store::PushJob;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::time::Duration;

#[derive(Deserialize)]
struct Account {
    sub_account: String,
    project_id: String,
    key_id: String,
    private_key: String,
}

pub(crate) struct PushKit {
    issuer: String,
    project: String,
    kid: String,
    signing: signature::RsaKeyPair,
    storage: aead::LessSafeKey,
    pub(crate) test: bool,
    category: String,
}

impl PushKit {
    pub fn load() -> anyhow::Result<Option<Self>> {
        let Some(path) = std::env::var_os("ROVE_HUAWEI_SERVICE_ACCOUNT") else {
            return Ok(None);
        };
        let account: Account = private_json(path.into())?;
        let test = match std::env::var("ROVE_PUSH_MODE").as_deref() {
            Ok("production") => false,
            Ok("test") | Err(_) => true,
            _ => anyhow::bail!("Use test or production for ROVE_PUSH_MODE"),
        };
        let category = std::env::var("ROVE_PUSH_CATEGORY").unwrap_or_else(|_| "MARKETING".into());
        Ok(Some(Self::new(account, test, category)?))
    }
    fn new(account: Account, test: bool, category: String) -> anyhow::Result<Self> {
        anyhow::ensure!(
            (1..=32).contains(&account.project_id.len())
                && account.project_id.bytes().all(|b| b.is_ascii_digit())
                && !account.sub_account.is_empty()
                && !account.key_id.is_empty(),
            "Invalid Huawei service account"
        );
        anyhow::ensure!(
            (1..=48).contains(&category.len())
                && category
                    .bytes()
                    .all(|b| b.is_ascii_uppercase() || b == b'_'),
            "Invalid Push Kit category"
        );
        let der = STANDARD.decode(
            account
                .private_key
                .lines()
                .map(str::trim)
                .filter(|l| !l.starts_with("-----"))
                .collect::<String>(),
        )?;
        let signing = signature::RsaKeyPair::from_pkcs8(&der)
            .map_err(|_| anyhow::anyhow!("Expected PKCS#8 RSA signing key"))?;
        // A copied database alone cannot recover Push Kit device tokens.
        let key = Sha256::new()
            .chain_update(b"rove/push-token/v1\0")
            .chain_update(&der)
            .finalize();
        let storage =
            aead::LessSafeKey::new(aead::UnboundKey::new(&aead::AES_256_GCM, &key).unwrap());
        Ok(Self {
            issuer: account.sub_account,
            project: account.project_id,
            kid: account.key_id,
            signing,
            storage,
            test,
            category,
        })
    }
    fn seal(&self, device: &str, token: String) -> Result<Vec<u8>, ApiError> {
        let failure = || {
            ApiError::new(
                StatusCode::INTERNAL_SERVER_ERROR,
                "storage_error",
                "Push token encryption failed",
            )
        };
        let mut nonce = [0u8; 12];
        getrandom::fill(&mut nonce).map_err(|_| failure())?;
        let mut buf = token.into_bytes();
        self.storage
            .seal_in_place_append_tag(
                aead::Nonce::assume_unique_for_key(nonce),
                aead::Aad::from(device.as_bytes()),
                &mut buf,
            )
            .map_err(|_| failure())?;
        buf.extend(nonce);
        Ok(buf)
    }
    fn token<'a>(&self, device: &str, bytes: &'a mut [u8]) -> Option<&'a str> {
        let (body, nonce) = bytes.split_at_mut(bytes.len().checked_sub(12)?);
        let nonce = aead::Nonce::try_assume_unique_for_key(nonce).ok()?;
        std::str::from_utf8(
            self.storage
                .open_in_place(nonce, aead::Aad::from(device.as_bytes()), body)
                .ok()?,
        )
        .ok()
    }
    fn jwt(&self, iat: i64) -> Option<String> {
        let enc = |v: Value| URL_SAFE_NO_PAD.encode(v.to_string());
        let header = enc(json!({"alg":"PS256","typ":"JWT","kid":self.kid}));
        let claims = enc(
            json!({"iss":self.issuer,"aud":"https://oauth-login.cloud.huawei.com/oauth2/v3/token","iat":iat,"exp":iat+3600}),
        );
        let content = format!("{header}.{claims}");
        let mut signature = vec![0; self.signing.public().modulus_len()];
        self.signing
            .sign(
                &signature::RSA_PSS_SHA256,
                &SystemRandom::new(),
                content.as_bytes(),
                &mut signature,
            )
            .ok()?;
        Some(format!("{content}.{}", URL_SAFE_NO_PAD.encode(signature)))
    }
    fn payload(&self, job: &PushJob, token: &str, now: i64) -> Value {
        let (title, body) = push_copy(job);
        let digest = Sha256::digest(job.route.as_bytes());
        let notify_id = u32::from_be_bytes(digest[..4].try_into().unwrap()) & 0x7fffffff;
        json!({"payload":{"notification":{
            "category":self.category,"title":title,"body":body,"notifyId":notify_id,
            "foregroundShow":true, "clickAction":{"actionType":0,"data":{"machine_id":job.machine,"rove_route":job.route}}
        }},"target":{"token":[token]},"pushOptions":{"testMessage":self.test,"ttl":((job.expires-now)/1000).clamp(0,600)}})
    }
    async fn deliver(&self, job: &PushJob) -> Outcome {
        let Some(jwt) = self.jwt(now_ms() / 1000) else {
            return Outcome::Reject("signature".into());
        };
        let mut bytes = job.ciphertext.clone();
        let Some(token) = self.token(&job.device, &mut bytes) else {
            return Outcome::Reject("register_device_again".into());
        };
        let body = self.payload(job, token, now_ms());
        let settings = format!(
            "url = \"https://push-api.cloud.huawei.com/v3/{}/messages:send\"\nheader = \"Authorization: Bearer {jwt}\"\nheader = \"Content-Type: application/json\"\nheader = \"push-type: 0\"\ndata = \"{}\"\n",
            self.project,
            curl_quote(&body.to_string())
        );
        match post_json(settings).await {
            Ok((status, body)) => classify(status, &body),
            Err(_) => Outcome::Retry("transport".into()),
        }
    }
}

#[derive(Debug, PartialEq)]
enum Outcome {
    Accepted,
    Retry(String),
    Reject(String),
    InvalidToken,
}
fn classify(status: u16, body: &[u8]) -> Outcome {
    let v: Value = serde_json::from_slice(body).unwrap_or_default();
    let code = v["code"]
        .as_str()
        .filter(|v| v.len() == 8 && v.bytes().all(|b| b.is_ascii_digit()))
        .unwrap_or("invalid_response");
    let error = format!("HTTP {status}: {code}");
    match (status, code) {
        (200..=299, "80000000") => Outcome::Accepted,
        (408 | 429 | 500..=599, _) | (_, "81000001" | "80300029" | "80200005") => {
            Outcome::Retry(error)
        }
        (_, "80300007") => Outcome::InvalidToken,
        (200..=299, "invalid_response") => Outcome::Retry(error),
        _ => Outcome::Reject(error),
    }
}

// Preview is opt-in per pairing. Never use a prompt, session title or raw hook data.
fn preview_text(value: &str) -> bool {
    let lower = value.to_lowercase();
    !value.trim().is_empty()
        && value.chars().all(|c| c.is_alphanumeric() || " -，。！、；：,.!…（）()".contains(c))
        && !value.split(|c: char| !c.is_ascii_alphanumeric()).any(|s| s.len() >= 18)
        && !["secret","password","passwd","token","authorization","bearer","credential","api key",
            "apikey","api-key","private key","sk-","密钥","凭证","口令","密码","令牌","验证码","密碼",
            "sudo ","curl ","git ","npm ","cargo ","bash ","powershell ","ssh ","rm ","python ","http"]
            .iter().any(|s| lower.contains(s))
}

fn push_copy(job: &PushJob) -> (String, String) {
    let generic = notice_text(&job.kind);
    if !job.preview {
        return ("Rove".into(), generic.into());
    }
    let mut labels = vec!["Rove"];
    if let Some(name) = job.workspace.as_deref().filter(|s| preview_text(s) && s.chars().count() <= 32) {
        labels.push(name);
    }
    match job.provider.as_deref() {
        Some("codex") => labels.push("Codex"),
        Some("claude") => labels.push("Claude"),
        Some("grok") => labels.push("Grok"),
        _ => {}
    }
    let body = job.summary.as_deref()
        .filter(|s| job.kind == "completed" && preview_text(s))
        .unwrap_or(generic);
    (labels.join(" · "), body.chars().take(70).collect())
}

pub(crate) fn notice_text(kind: &str) -> &'static str {
    match kind {
        "attention" | "native_permission" => "有请求待处理",
        "completed" => "本轮已完成",
        "failed" | "hook_failed" => "本轮执行失败",
        "hook_permission_requested" => "原生会话需要权限，请在电脑上确认",
        "hook_notification" => "原生会话有新提醒",
        _ => "本轮已停止",
    }
}

pub fn start_push(store: StoreHandle) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let Some(kit) = store.push.as_ref() else {
            return;
        };
        let mut shutdown = store.shutdown.subscribe();
        loop {
            tokio::select! {_=shutdown.changed()=>break,_=tokio::time::sleep(Duration::from_secs(1))=>{}}
            for _ in 0..32 {
                let job = match store.run(|s| s.claim_push(now_ms())).await {
                    Ok(Some(j)) => j,
                    Ok(None) => break,
                    Err(e) => {
                        eprintln!("Push queue: {e}");
                        break;
                    }
                };
                let outcome =
                    tokio::select! {_=shutdown.changed()=>return,result=kit.deliver(&job)=>result};
                if let Err(e) = store
                    .run(move |s| {
                        let error = match &outcome {
                            Outcome::Reject(msg) | Outcome::Retry(msg) => Some(msg.as_str()),
                            _ => None,
                        };
                        s.finish_push(
                            &job,
                            error,
                            matches!(outcome, Outcome::Retry(_)),
                            outcome == Outcome::InvalidToken,
                            now_ms(),
                        )
                    })
                    .await
                {
                    eprintln!("Push receipt: {e}");
                }
            }
        }
    })
}

pub(crate) async fn status(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
) -> Result<Json<Value>, ApiError> {
    let paired = principal.id.is_some();
    let (enabled, preview) = match principal.id {
        Some(id) => state.store.run(move |s| Ok((s.push_enabled(&id)?,s.push_preview(&id)?))).await?,
        None => (false,false),
    };
    Ok(Json(
        json!({"configured":state.store.push.is_some(),"test":state.store.push.as_ref().map(|k|k.test),"paired":paired,"enabled":enabled,"preview":preview}),
    ))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Registration {
    enabled: bool,
    token: Option<String>,
    preview: Option<bool>,
}
pub(crate) async fn register(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Json(data): Json<Registration>,
) -> Result<Json<Value>, ApiError> {
    let device = principal.id.ok_or_else(|| {
        ApiError::new(
            StatusCode::FORBIDDEN,
            "pair_required",
            "Pair a device first",
        )
    })?;
    let machine = crate::identity::secret(16)?;
    let target = if data.enabled {
        let kit = state.store.push.as_ref().ok_or_else(|| {
            ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "push_not_configured",
                "Configure Push Kit on this computer",
            )
        })?;
        let token = data
            .token
            .filter(|v| (16..=4096).contains(&v.len()) && v.bytes().all(|b| b.is_ascii_graphic()))
            .ok_or_else(|| {
                ApiError::new(
                    StatusCode::BAD_REQUEST,
                    "invalid_token",
                    "Invalid push token",
                )
            })?;
        Some((hash(&token), kit.seal(&device, token)?))
    } else {
        None
    };
    state
        .store
        .run(move |s| {
            if s.setting("machine_id")?.is_none() {
                s.save_setting("machine_id", &machine)?;
            }
            s.set_push(
                &device,
                target.as_ref().map(|(k, v)| (k.as_str(), v.as_slice())),
                data.preview,
            )
        })
        .await?;
    Ok(Json(json!({"enabled":data.enabled})))
}
pub(crate) async fn notice(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    Ok(Json(
        state
            .store
            .run(move |s| s.notice_detail(&id, false))
            .await?,
    ))
}
pub(crate) async fn resolve(
    State(state): State<AppState>,
    Path(route): Path<String>,
) -> Result<Json<Value>, ApiError> {
    Ok(Json(
        state
            .store
            .run(move |s| s.notice_detail(&route, true))
            .await?,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn push_business_status_is_required() {
        assert_eq!(classify(200, br#"{"code":"80000000"}"#), Outcome::Accepted);
        assert_eq!(
            classify(200, br#"{"code":"80300007"}"#),
            Outcome::InvalidToken
        );
        assert!(matches!(
            classify(200, br#"{"code":"80200001"}"#),
            Outcome::Reject(_)
        ));
        assert!(matches!(classify(200, b""), Outcome::Retry(_)));
        assert!(matches!(classify(429, b""), Outcome::Retry(_)));
    }
    #[test]
    fn push_signs_ps256_binds_tokens_and_keeps_click_data_opaque() {
        let key = std::process::Command::new("openssl")
            .args([
                "genpkey",
                "-algorithm",
                "RSA",
                "-pkeyopt",
                "rsa_keygen_bits:2048",
            ])
            .output()
            .unwrap();
        assert!(key.status.success());
        let kit = PushKit::new(
            Account {
                sub_account: "account".into(),
                project_id: "123".into(),
                key_id: "key".into(),
                private_key: String::from_utf8(key.stdout).unwrap(),
            },
            true,
            "MARKETING".into(),
        )
        .unwrap();
        let jwt = kit.jwt(123).unwrap();
        let (signed, sig) = jwt.rsplit_once('.').unwrap();
        signature::UnparsedPublicKey::new(
            &signature::RSA_PSS_2048_8192_SHA256,
            kit.signing.public().as_ref(),
        )
        .verify(signed.as_bytes(), &URL_SAFE_NO_PAD.decode(sig).unwrap())
        .unwrap();
        let encrypted = kit.seal("d", "token".into()).unwrap();
        assert!(kit.token("other", &mut encrypted.clone()).is_none());
        assert_eq!(kit.token("d", &mut encrypted.clone()), Some("token"));
        let mut job = PushJob {
            id: "secret-session".into(),
            device: "d".into(),
            fingerprint: "f".into(),
            ciphertext: encrypted,
            route: "opaque".into(),
            machine: "machine".into(),
            kind: "attention".into(),
            expires: 601000,
            attempt: 1,
            preview: false,
            workspace: Some("RoveApp".into()),
            provider: Some("codex".into()),
            summary: Some("完成预览，测试通过".into()),
        };
        let body = kit.payload(&job, "token", 1000);
        assert_eq!(
            body["payload"]["notification"]["clickAction"]["data"],
            json!({"machine_id":"machine","rove_route":"opaque"})
        );
        assert!(!body.to_string().contains("secret-session"));
        assert!(!body.to_string().contains("RoveApp"));
        job.preview = true;
        job.kind = "completed".into();
        let enriched = kit.payload(&job, "token", 1000);
        let msg = &enriched["payload"]["notification"];
        assert_eq!(msg["title"],"Rove · RoveApp · Codex");
        assert_eq!(msg["body"],"完成预览，测试通过");
        assert_eq!(msg["clickAction"],body["payload"]["notification"]["clickAction"]);
        for sensitive in ["secret-key", "密码 123456","/root/projects","git status","curl https://example.org","Bearer abc"] {
            job.summary = Some(sensitive.into());
            assert_eq!(push_copy(&job).1,notice_text("completed"));
        }
        assert_eq!(body["pushOptions"], json!({"ttl":600,"testMessage":true}));
    }
}
