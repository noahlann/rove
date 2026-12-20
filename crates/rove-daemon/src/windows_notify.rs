use crate::{StoreHandle, now_ms, push::notice_text};
use base64::{Engine, engine::general_purpose::STANDARD};
use rove_store::WebNotification;
use serde_json::Value;
use std::{collections::VecDeque, net::SocketAddr, process::Stdio, time::Duration};
use tokio::{io::AsyncWriteExt, process::Command, sync::broadcast::error::RecvError, time};
// The script is constant. Only a locally constructed XML document arrives on stdin.
const TOAST: &str = r#"
$ErrorActionPreference = 'Stop'
$app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
$manager = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime]
$notifier = $manager::CreateToastNotifier($app)
if ($notifier.Setting.ToString() -ne 'Enabled') { throw $notifier.Setting.ToString() }
$doc = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType=WindowsRuntime]::new()
$doc.LoadXml([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([Console]::ReadLine())))
$toast = [Windows.UI.Notifications.ToastNotification, Windows.UI.Notifications, ContentType=WindowsRuntime]::new($doc)
$toast.Group = 'Rove'
$toast.ExpirationTime = [DateTimeOffset]::Now.AddMinutes(10)
$notifier.Show($toast)
"#;

fn xml_text(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn message(n: &WebNotification, prefs: &Value, address: SocketAddr, now: i64) -> Option<String> {
    let preference = match n.status.as_str() {
        "open" => "notify_waiting",
        "completed" | "interrupted" | "failed" | "stopped" => "notify_finished",
        _ => return None,
    };
    if prefs[preference] == false || n.read_at_ms.is_some() || n.created_at_ms <= now - 600_000 {
        return None;
    }
    let route = n.route.as_deref()?;
    if route.len() != 32 || !route.bytes().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    let action = if address.ip().is_loopback() {
        format!(r#" activationType="protocol" launch="http://{address}/#notice={route}""#)
    } else {
        String::new()
    };
    let mut labels = vec!["Rove"];
    labels.extend(n.workspace_name.as_deref());
    labels.extend(n.provider.as_deref());
    labels.extend(n.result_title.as_deref());
    let title = xml_text(&labels.join(" · "));
    let text = xml_text(n.summary.as_deref().unwrap_or_else(|| notice_text(&n.kind)));
    let audio = if prefs["notify_sound"] == false {
        r#"<audio silent="true"/>"#
    } else {
        r#"<audio src="ms-winsoundevent:Notification.Default"/>"#
    };
    Some(format!(
        r#"<toast{action}><visual><binding template="ToastGeneric"><text>{title}</text><text>{text}</text></binding></visual>{audio}</toast>"#
    ))
}

async fn show(xml: &str) -> anyhow::Result<()> {
    let mut child = Command::new("powershell.exe")
        .args([
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            TOAST,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let mut input = child
        .stdin
        .take()
        .ok_or_else(|| anyhow::anyhow!("no stdin"))?;
    input
        .write_all(format!("{}\n", STANDARD.encode(xml)).as_bytes())
        .await?;
    drop(input);
    let status = child.wait().await?;
    anyhow::ensure!(status.success(), "PowerShell: {status}");
    Ok(())
}

pub fn start_windows_notify(
    store: StoreHandle,
    address: SocketAddr,
) -> Option<tokio::task::JoinHandle<()>> {
    if std::env::var("ROVE_WINDOWS_NOTIFY").as_deref() != Ok("1") {
        return None;
    }
    let mut events = store.desktop.subscribe();
    let mut shutdown = store.shutdown.subscribe();
    Some(tokio::spawn(async move {
        let mut seen = VecDeque::with_capacity(256);
        loop {
            let (id, ready) = tokio::select! {
                _ = shutdown.changed() => break,
                event = events.recv() => match event {
                    Ok(id) => id,
                    Err(RecvError::Lagged(n)) => {eprintln!("Windows notifications: skipped {n}");continue;},
                    Err(RecvError::Closed) => break,
                }
            };
            let digest = crate::identity::hash(&id);
            if seen.contains(&digest) {
                continue;
            }
            let delay = ready.saturating_sub(now_ms()).clamp(0, 2000);
            if delay > 0 {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = time::sleep(Duration::from_millis(delay as u64)) => {}
                }
            }
            let result = store
                .run(move |s| {
                    let n = s.notification(&id)?;
                    let prefs = s
                        .setting("notification_preferences")?
                        .and_then(|p| serde_json::from_str(&p).ok())
                        .unwrap_or_default();
                    Ok(message(&n, &prefs, address, now_ms()))
                })
                .await;
            let xml = match result {
                Ok(Some(xml)) => xml,
                Ok(None) => continue,
                Err(error) => {
                    eprintln!("Windows notification lookup: {error}");
                    continue;
                }
            };
            if seen.len() == 256 {
                seen.pop_front();
            }
            seen.push_back(digest);
            tokio::select! {
                _ = shutdown.changed() => break,
                sent = time::timeout(Duration::from_secs(5),show(&xml)) => match sent {
                    Ok(Ok(())) => {},
                    Ok(Err(error)) => eprintln!("Windows notification: {error}"),
                    Err(_) => eprintln!("Windows notification timeout"),
                }
            }
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = time::sleep(Duration::from_millis(750)) => {}
            }
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn desktop_alerts_are_private_current_and_preference_gated() {
        let mut n = WebNotification {
            id: "not-a-route".into(),
            task_id: "private-project".into(),
            runtime_epoch: "private-session".into(),
            kind: "attention".into(),
            status: "open".into(),
            created_at_ms: 5,
            read_at_ms: None,
            route: Some("a".repeat(32)),
            result_title: None,
            summary: None,
            provider: None,
            workspace_name: None,
            terminal_id: None,
        };
        let addr = "127.0.0.1:4783".parse().unwrap();
        let xml = message(&n, &Value::Null, addr, 6).unwrap();
        assert!(xml.contains("ms-winsoundevent:Notification.Default"));
        let muted = message(&n, &json!({"notify_sound":false}), addr, 6).unwrap();
        assert!(muted.contains(r#"<audio silent="true"/>"#) && !muted.contains("ms-winsoundevent"));
        assert!(xml.contains("http://127.0.0.1:4783/#notice="));
        assert!(!xml.contains("private") && !xml.contains("not-a-route"));
        assert!(message(&n, &json!({"notify_waiting":false}), addr, 6).is_none());
        assert!(message(&n, &Value::Null, addr, 600005).is_none());
        n.status = "resolved".into();
        assert!(message(&n, &Value::Null, addr, 6).is_none());
        n.status = "completed".into();
        n.kind = "completed".into();
        assert!(message(&n, &json!({"notify_finished":false}), addr, 6).is_none());
        assert!(
            message(&n, &Value::Null, addr, 6)
                .unwrap()
                .contains("本轮已完成")
        );
        n.result_title = Some("R&D".into());
        n.summary = Some("完成 <table> & 测试".into());
        let xml = message(&n, &Value::Null, addr, 6).unwrap();
        assert!(xml.contains("R&amp;D") && xml.contains("完成 &lt;table&gt; &amp; 测试"));
        n.read_at_ms = Some(6);
        assert!(message(&n, &Value::Null, addr, 6).is_none());
        n.read_at_ms = None;
        n.route = Some("<unexpected>".into());
        assert!(message(&n, &Value::Null, addr, 6).is_none());
    }
}
