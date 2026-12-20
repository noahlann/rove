//! Transport-independent workbench client. Hosts move bytes; this module owns
//! cursor checks, bounded projections and the validity of remote controls.
use crate::workbench::{MessageContent, TaskView, WorkItem};
use serde_json::{Value, json};
use thiserror::Error;

const MAX_FRAME: usize = 2 * 1024 * 1024;
const WINDOW: usize = 128 * 1024;

#[derive(Debug, Error)]
pub enum ClientError {
    #[error("Invalid client frame: {0}")]
    Invalid(String),
    #[error("The stream needs a fresh snapshot")]
    Resync,
    #[error("Reconnect and refresh before controlling this execution")]
    Offline,
}

#[derive(Default)]
pub struct WorkbenchClient {
    task: Option<TaskView>,
    selected: Option<String>,
    fresh: bool,
}

fn bytes(item: &WorkItem) -> usize {
    item.text.len()
        + item.id.len()
        + item.kind.len()
        + item.status.len()
        + item.command.as_ref().map_or(0, String::len)
        + item.cwd.as_ref().map_or(0, String::len)
        + item
            .content
            .iter()
            .map(|part| match part {
                MessageContent::Text { text } => text.len(),
                MessageContent::Image { source } => source.len(),
            })
            .sum::<usize>()
        + item
            .changes
            .iter()
            .map(|change| {
                change.path.len()
                    + change.diff.len()
                    + change.move_path.as_ref().map_or(0, String::len)
            })
            .sum::<usize>()
}

fn trim(task: &mut TaskView) -> Vec<String> {
    let mut removed = Vec::new();
    let mut total = task.items.iter().map(bytes).sum::<usize>();
    while task.items.len() > 128 || total > WINDOW {
        let item = task.items.remove(0);
        total -= bytes(&item);
        removed.push(item.id);
        task.trimmed = true;
    }
    removed
}

fn limit_item(item: &WorkItem) -> Result<(), ClientError> {
    if item.id.len() > 256
        || bytes(item) > 40 * 1024
        || item.content.len() > 16
        || item.changes.len() > 32
    {
        return Err(ClientError::Invalid(
            "item exceeds its resource budget".into(),
        ));
    }
    Ok(())
}

impl WorkbenchClient {
    pub fn apply(&mut self, encoded: &[u8]) -> Result<Value, ClientError> {
        let result = self.apply_frame(encoded);
        if matches!(result, Err(ClientError::Resync | ClientError::Invalid(_))) {
            self.fresh = false;
            self.task = None;
        }
        result
    }

    fn apply_frame(&mut self, encoded: &[u8]) -> Result<Value, ClientError> {
        if encoded.len() > MAX_FRAME {
            return Err(ClientError::Invalid("frame exceeds 2 MiB".into()));
        }
        let frame: Value = serde_json::from_slice(encoded)
            .map_err(|error| ClientError::Invalid(error.to_string()))?;
        let kind = frame["type"].as_str().unwrap_or("");
        match kind {
            "fence" => self.fence(),
            "select" => {
                self.selected = frame["task_id"].as_str().map(str::to_owned);
                self.task = None;
                self.fresh = false;
                Ok(json!({"type":"selected","task_id":self.selected}))
            }
            "transport_lost" | "resync_required" => {
                self.fresh = false;
                self.task = None;
                Ok(json!({"type":"connection","fresh":false,"resync":kind=="resync_required"}))
            }
            "caught_up" => {
                self.fresh = self.selected.is_none() || self.task.is_some();
                Ok(json!({"type":"connection","fresh":self.fresh}))
            }
            "task_snapshot" => {
                if frame["task"]["items"]
                    .as_array()
                    .is_some_and(|items| items.len() > 512)
                {
                    return Err(ClientError::Invalid(
                        "snapshot item count exceeds budget".into(),
                    ));
                }
                let mut task: TaskView = serde_json::from_value(frame["task"].clone())
                    .map_err(|error| ClientError::Invalid(error.to_string()))?;
                if Some(task.id.as_str()) != self.selected.as_deref() {
                    return Ok(json!({"type":"ignored"}));
                }
                if task.requests.len() > 32
                    || serde_json::to_vec(&task.requests).map_or(true, |v| v.len() > 64 * 1024)
                {
                    return Err(ClientError::Invalid("requests exceed budget".into()));
                }
                for item in &task.items {
                    limit_item(item)?;
                }
                trim(&mut task);
                self.task = Some(task.clone());
                self.fresh = false;
                Ok(json!({"type":"snapshot","task":task,"summary":task.summary()}))
            }
            "update" => self.update(&frame),
            "overview" | "summary" | "notification" | "authenticated" => Ok(frame),
            "error" => {
                self.fresh = false;
                self.task = None;
                Ok(frame)
            }
            _ => Err(ClientError::Invalid("unknown frame".into())),
        }
    }

    fn update(&mut self, frame: &Value) -> Result<Value, ClientError> {
        if frame["task_id"].as_str() != self.selected.as_deref() {
            return Ok(json!({"type":"ignored"}));
        }
        let task = self.task.as_mut().ok_or(ClientError::Resync)?;
        let cursor = frame["cursor"]
            .as_str()
            .and_then(|value| value.parse::<u64>().ok())
            .ok_or_else(|| ClientError::Invalid("invalid cursor".into()))?;
        if cursor <= task.cursor {
            return Ok(json!({"type":"ignored"}));
        }
        if task.cursor.checked_add(1) != Some(cursor) {
            self.fresh = false;
            return Err(ClientError::Resync);
        }
        let event = &frame["event"];
        let patch = match event["type"].as_str() {
            Some("item") => {
                let item: WorkItem = serde_json::from_value(event["item"].clone())
                    .map_err(|error| ClientError::Invalid(error.to_string()))?;
                limit_item(&item)?;
                if let Some(old) = task.items.iter_mut().find(|old| old.id == item.id) {
                    *old = item.clone();
                } else {
                    task.items.push(item.clone());
                }
                json!({"type":"item","item":item})
            }
            Some("delta") => {
                let id = event["item_id"].as_str().unwrap_or("");
                let Some(item) = task.items.iter_mut().find(|item| item.id == id) else {
                    self.fresh = false;
                    return Err(ClientError::Resync);
                };
                let text = event["text"]
                    .as_str()
                    .ok_or_else(|| ClientError::Invalid("invalid delta".into()))?;
                item.text.push_str(text);
                if item.text.len() > 16384 {
                    let mut start = item.text.len() - 16384;
                    while !item.text.is_char_boundary(start) {
                        start += 1;
                    }
                    item.text = item.text[start..].to_owned();
                    item.truncated = true;
                }
                json!({"type":"item","item":item})
            }
            Some("state") => {
                if event["task"]["runtime_epoch"].as_str() != Some(&task.runtime_epoch)
                    || event["task"]["history_generation"].as_str().unwrap_or("")
                        != task.history_generation
                {
                    self.fresh = false;
                    return Err(ClientError::Resync);
                }
                let requests = serde_json::from_value::<Vec<crate::workbench::HumanRequest>>(
                    event["requests"].clone(),
                )
                .map_err(|error| ClientError::Invalid(error.to_string()))?;
                if requests.len() > 32
                    || serde_json::to_vec(&requests).map_or(true, |bytes| bytes.len() > 65536)
                {
                    return Err(ClientError::Invalid("request budget".into()));
                }
                task.requests = requests;
                if let Some(agent) = event["task"].get("subagent") {
                    task.subagent = serde_json::from_value(agent.clone())
                        .map_err(|error| ClientError::Invalid(error.to_string()))?;
                }
                for (key, target) in [
                    ("status", &mut task.status),
                    ("title", &mut task.title),
                    ("model", &mut task.model),
                ] {
                    if let Some(text) = event["task"][key].as_str() {
                        *target = text.to_owned();
                    }
                }
                task.turn_id = event["turn_id"].as_str().map(str::to_owned);
                task.error = event["error"].as_str().map(str::to_owned);
                task.goal = serde_json::from_value(event["goal"].clone())
                    .map_err(|error| ClientError::Invalid(error.to_string()))?;
                task.collaboration_mode = event["collaboration_mode"].as_str().map(str::to_owned);
                task.effort = event["effort"].as_str().map(str::to_owned);
                task.service_tier = event["service_tier"].as_str().map(str::to_owned);
                task.token_usage = serde_json::from_value(event["token_usage"].clone()).ok();
                json!({"type":"state","task":task.summary(),"requests":task.requests,"turn_id":task.turn_id,"error":task.error,"goal":task.goal,"collaboration_mode":task.collaboration_mode,"effort":task.effort,"service_tier":task.service_tier,"token_usage":task.token_usage})
            }
            _ => return Err(ClientError::Invalid("unknown update".into())),
        };
        task.cursor = cursor;
        let removed = trim(task);
        Ok(
            json!({"type":"patch","cursor":cursor.to_string(),"patch":patch,"removed":removed,"trimmed":task.trimmed}),
        )
    }

    pub fn fence(&self) -> Result<Value, ClientError> {
        if !self.fresh {
            return Err(ClientError::Offline);
        }
        let task = self.task.as_ref().ok_or(ClientError::Offline)?;
        Ok(json!({"runtime_epoch":task.runtime_epoch,"history_generation":task.history_generation}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn snapshot() -> Value {
        json!({"type":"task_snapshot","task":{"id":"thread","runtime_epoch":"epoch","history_generation":"g","title":"test","workspace":{"id":"w","name":"w","path":"/tmp"},"model":"model","status":"running","turn_id":"turn","items":[],"requests":[],"error":null,"updated_at_ms":0,"cursor":"9007199254740993"}})
    }
    fn feed(client: &mut WorkbenchClient, value: Value) -> Result<Value, ClientError> {
        client.apply(value.to_string().as_bytes())
    }
    #[test]
    fn gaps_and_replaced_generations_disable_controls_until_fresh_snapshot() {
        let mut client = WorkbenchClient::default();
        feed(&mut client, json!({"type":"select","task_id":"thread"})).unwrap();
        feed(&mut client, snapshot()).unwrap();
        assert!(client.fence().is_err());
        feed(&mut client, json!({"type":"caught_up"})).unwrap();
        assert_eq!(client.fence().unwrap()["runtime_epoch"], "epoch");
        let frame = json!({"type":"update","task_id":"thread","cursor":"9007199254740995","event":{"type":"delta","item_id":"x","text":"lost"}});
        assert!(matches!(feed(&mut client, frame), Err(ClientError::Resync)));
        assert!(client.fence().is_err());
        feed(&mut client, snapshot()).unwrap();
        feed(&mut client, json!({"type":"caught_up"})).unwrap();
        assert!(matches!(
            feed(
                &mut client,
                json!({"type":"update","task_id":"thread","cursor":"9007199254740994","event":{"type":"state","task":{"runtime_epoch":"new","history_generation":"new"},"requests":[]}})
            ),
            Err(ClientError::Resync)
        ));
    }
    #[test]
    fn snapshot_and_state_refresh_the_selected_session_summary() {
        let mut client = WorkbenchClient::default();
        feed(&mut client, json!({"type":"select","task_id":"thread"})).unwrap();
        let mut frame = snapshot();
        frame["task"]["subagent"] = json!({"parent_id":"parent","name":"Scout"});
        frame["task"]["requests"] = json!([{
            "id":"a", "native_id":1, "kind":"command", "item_id":"x", "turn_id":"turn",
            "reason":"test", "questions":[], "status":"open"
        }]);
        let initial = feed(&mut client, frame).unwrap();
        assert_eq!(initial["summary"]["pending_count"], 1);
        let frame = json!({"type":"update","task_id":"thread","cursor":"9007199254740994",
            "event":{"type":"state","task":{"id":"thread","runtime_epoch":"epoch","history_generation":"g"},
                "requests":[]}});
        let update = feed(&mut client, frame).unwrap();
        assert_eq!(update["patch"]["task"]["pending_count"], 0);
        assert_eq!(update["patch"]["task"]["subagent"]["parent_id"], "parent");
    }

    #[test]
    fn service_tier_and_catalog_effort_survive_snapshot_and_updates() {
        let mut client = WorkbenchClient::default();
        feed(&mut client, json!({"type":"select","task_id":"thread"})).unwrap();
        let mut frame = snapshot();
        frame["task"]["service_tier"] = json!("priority");
        let initial = feed(&mut client, frame).unwrap();
        assert_eq!(initial["task"]["service_tier"], "priority");
        let frame = json!({"type":"update","task_id":"thread","cursor":"9007199254740994",
            "event":{"type":"state","task":{"id":"thread","runtime_epoch":"epoch","history_generation":"g"},
                "requests":[],"effort":"persistant","service_tier":null}});
        let update = feed(&mut client, frame).unwrap();
        assert_eq!(update["patch"]["effort"], "persistant");
        assert_eq!(update["patch"].get("service_tier"), Some(&Value::Null));
        assert!(client.task.unwrap().service_tier.is_none());
    }

    #[test]
    fn duplicate_frames_do_not_duplicate_items_and_output_is_incremental() {
        let mut client = WorkbenchClient::default();
        feed(&mut client, json!({"type":"select","task_id":"thread"})).unwrap();
        feed(&mut client, snapshot()).unwrap();
        let frame = json!({"type":"update","task_id":"thread","cursor":"9007199254740994","event":{"type":"item","item":{"id":"answer","kind":"assistant","text":"hi","status":"running","command":null,"cwd":null,"exit_code":null}}});
        let patch = feed(&mut client, frame.clone()).unwrap();
        assert!(patch.get("task").is_none());
        assert_eq!(patch["patch"]["item"]["text"], "hi");
        assert_eq!(feed(&mut client, frame).unwrap()["type"], "ignored");
        let patch=feed(&mut client,json!({"type":"update","task_id":"thread","cursor":"9007199254740995","event":{"type":"delta","item_id":"answer","text":"你好".repeat(10000)}})).unwrap();
        assert!(patch["patch"]["item"]["truncated"].as_bool().unwrap());
        assert!(client.task.as_ref().unwrap().items[0].text.len() <= 16384);
    }
    #[test]
    fn stale_barriers_cannot_restore_control_and_retention_has_a_byte_budget() {
        let mut client = WorkbenchClient::default();
        feed(&mut client, json!({"type":"select","task_id":"thread"})).unwrap();
        let mut frame = snapshot();
        frame["task"]["items"] = Value::Array((0..20).map(|id| json!({"id":id.to_string(),"kind":"assistant","status":"completed","text":"x".repeat(12000)})).collect());
        let result = feed(&mut client, frame).unwrap();
        assert_eq!(result["task"]["trimmed"], true);
        assert!(
            client
                .task
                .as_ref()
                .unwrap()
                .items
                .iter()
                .map(bytes)
                .sum::<usize>()
                <= WINDOW
        );
        feed(&mut client, json!({"type":"caught_up"})).unwrap();
        feed(&mut client, json!({"type":"transport_lost"})).unwrap();
        feed(&mut client, json!({"type":"caught_up"})).unwrap();
        assert!(client.fence().is_err());
        feed(&mut client, snapshot()).unwrap();
        feed(&mut client, json!({"type":"caught_up"})).unwrap();
        assert!(client.fence().is_ok());
        assert!(feed(&mut client, json!({"type":"update","task_id":"thread","cursor":"9007199254740995","event":{"type":"item"}})).is_err());
        feed(&mut client, json!({"type":"caught_up"})).unwrap();
        assert!(client.fence().is_err());
    }
}
