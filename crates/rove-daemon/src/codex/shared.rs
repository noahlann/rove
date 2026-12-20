use super::projection::{bound, project_item};
use super::{Actor, MAX_TASKS, RPC_TIMEOUT, live_epoch, write_native};
use rove_core::workbench::{Subagent, TaskView, Workspace};
use serde_json::{Value, json};
use std::collections::HashSet;
use tokio::{sync::mpsc, time::timeout};

fn loaded_ids(result: &Value) -> Result<HashSet<String>, String> {
    let data = result["data"]
        .as_array()
        .ok_or("Incompatible Codex thread/loaded/list: expected a data array")?;
    data.iter()
        .take(MAX_TASKS)
        .map(|value| {
            value
                .as_str()
                .filter(|id| !id.trim().is_empty())
                .map(str::to_owned)
                .ok_or_else(|| {
                    "Incompatible Codex thread/loaded/list: expected thread IDs".to_owned()
                })
        })
        .collect()
}

#[cfg(test)]
#[test]
fn discovery_does_not_treat_an_incompatible_response_as_no_sessions() {
    assert!(
        loaded_ids(&json!({"data":[],"extra":true}))
            .unwrap()
            .is_empty()
    );
    assert!(loaded_ids(&json!({"data":["first",{"id":"second"}]})).is_err());
    assert!(loaded_ids(&json!({"items":[]})).is_err());
}

pub(super) fn subagent(thread: &Value) -> Option<Subagent> {
    let spawn = &thread["source"]["subAgent"]["thread_spawn"];
    let parent = thread["parentThreadId"]
        .as_str()
        .or_else(|| spawn["parent_thread_id"].as_str())
        .filter(|id| !id.is_empty() && id.len() <= 256 && Some(*id) != thread["id"].as_str())?;
    let name = [
        &thread["agentNickname"],
        &spawn["agent_nickname"],
        &thread["agentRole"],
        &spawn["agent_role"],
    ]
    .into_iter()
    .filter_map(Value::as_str)
    .find(|name| !name.trim().is_empty())
    .unwrap_or("子 Agent");
    Some(Subagent {
        parent_id: parent.to_owned(),
        name: name.chars().take(64).collect(),
    })
}

#[test]
fn subagent_uses_only_native_parentage() {
    let agent = subagent(&json!({"id":"child","source":{"subAgent":{"thread_spawn":{
        "parent_thread_id":"root","agent_nickname":"Scout"
    }}}}))
    .unwrap();
    assert_eq!(agent.parent_id, "root");
    assert_eq!(agent.name, "Scout");
    assert!(subagent(&json!({"id":"child","forkedFromId":"root"})).is_none());
    assert!(subagent(&json!({"id":"child","parentThreadId":"child"})).is_none());
}

fn native_status(thread: &Value) -> &'static str {
    match thread["status"]["type"].as_str() {
        Some("active") => "running",
        Some("idle") => "idle",
        Some("systemError") => "failed",
        _ => "offline",
    }
}

impl Actor {
    pub(super) async fn reconnect(
        &mut self,
        connection: super::transport::Connection,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<(), String> {
        if !connection.shared || connection.child.is_some() {
            return Err("Shared reconnection cannot take ownership of a new engine".into());
        }
        self.input = connection.input;
        *native = connection.receiver;
        self.epoch = connection.epoch;
        self.version = connection.version;
        self.subscriptions.clear();
        self.hydrated.clear();
        for task in self.tasks.values_mut() {
            task.items.clear();
            task.requests.clear();
            task.turn_id = None;
            task.error = None;
        }
        self.discover(native).await?;
        self.diagnostic = None;
        self.reconnect_delay = std::time::Duration::from_secs(1);
        let frame: axum::extract::ws::Utf8Bytes =
            json!({"type":"resync_required","code":"native_reconnected"})
                .to_string()
                .into();
        let _ = self.updates.send(std::sync::Arc::new(super::Update {
            task_id: String::new(),
            summary: true,
            summary_frame: Some(frame.clone()),
            frame,
        }));
        Ok(())
    }

    // Consume interleaved native events while awaiting a bounded metadata/history RPC.
    pub(super) async fn call(
        &mut self,
        method: &str,
        params: Value,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<Value, String> {
        self.serial += 1;
        let id = format!("rove-read-{}", self.serial);
        write_native(
            &mut self.input,
            &json!({"id":id,"method":method,"params":params}),
        )
        .await?;
        timeout(RPC_TIMEOUT, async {
            loop {
                let message = native.recv().await.ok_or("Native connection closed")??;
                if message["id"] == id && message.get("method").is_none() {
                    if let Some(error) = message.get("error") {
                        return Err(error["message"]
                            .as_str()
                            .unwrap_or("Native request failed")
                            .to_owned());
                    }
                    return Ok(message["result"].clone());
                }
                self.native_message(message).await?;
            }
        })
        .await
        .map_err(|_| "Native read timed out; existing work was left running".to_owned())?
    }

    pub(super) async fn loaded_threads(
        &mut self,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<HashSet<String>, String> {
        let result = self
            .call("thread/loaded/list", json!({"limit":MAX_TASKS}), native)
            .await
            .map_err(|error| format!("Codex {} thread/loaded/list: {error}", self.version))?;
        loaded_ids(&result)
    }

    pub(super) async fn discover(
        &mut self,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<(), String> {
        let ids = self.loaded_threads(native).await?;
        for id in &ids {
            let result = self
                .call(
                    "thread/read",
                    json!({"threadId":id,"includeTurns":false}),
                    native,
                )
                .await?;
            self.metadata(&result["thread"], true)?;
            if let Err(error) = self.subscribe_existing(id, native).await {
                if let Some(task) = self.tasks.get_mut(id) {
                    task.status = "offline".into();
                    task.error = Some(error);
                }
                self.hydrated.insert(id.clone());
            }
        }
        for task in self.tasks.values_mut() {
            if live_epoch(&self.epoch, &task.runtime_epoch) && !ids.contains(&task.id) {
                task.status = "offline".into();
                for request in &mut task.requests {
                    request.status = "unavailable".into();
                }
                self.hydrated.remove(&task.id);
                self.subscriptions.remove(&task.id);
            }
        }
        Ok(())
    }

    pub(super) fn metadata(&mut self, thread: &Value, loaded: bool) -> Result<String, String> {
        let id = thread["id"]
            .as_str()
            .ok_or("Native thread has no ID")?
            .to_owned();
        let path = thread["cwd"].as_str().unwrap_or("");
        let workspace = self
            .workspaces
            .iter()
            .find(|workspace| workspace.path == path)
            .cloned()
            .unwrap_or_else(|| Workspace {
                id: path.into(),
                name: std::path::Path::new(path)
                    .file_name()
                    .and_then(|name| name.to_str())
                    .unwrap_or("工作区")
                    .into(),
                path: path.into(),
            });
        let fallback_title = format!(
            "Codex · {}",
            id.get(id.len().saturating_sub(8)..).unwrap_or(&id)
        );
        let title = thread["name"]
            .as_str()
            .filter(|name| !name.trim().is_empty())
            .or_else(|| {
                thread["preview"]
                    .as_str()
                    .filter(|text| !text.trim().is_empty())
            })
            .unwrap_or(&fallback_title)
            .chars()
            .take(100)
            .collect::<String>();
        let updated = thread["updatedAt"]
            .as_i64()
            .unwrap_or(crate::now_ms() / 1000)
            * 1000;
        if let Some(task) = self.tasks.get_mut(&id) {
            task.title = title;
            task.subagent = subagent(thread);
            if !self.subscriptions.contains(&id)
                && let Some(model) = thread["model"].as_str()
            {
                task.model = model.into();
            }
            task.workspace = workspace;
            task.updated_at_ms = updated;
            if loaded {
                if !live_epoch(&self.epoch, &task.runtime_epoch) {
                    task.items.clear();
                    task.requests.clear();
                    task.error = None;
                    task.turn_id = None;
                    task.history_cursor = None;
                    self.hydrated.remove(&id);
                    task.runtime_epoch =
                        format!("{}/{}-{}", self.epoch, crate::now_ms(), self.serial);
                }
                if !self.pending.values().any(|pending| {
                    pending.task_id.as_deref() == Some(id.as_str()) && pending.kind == "message"
                }) {
                    let status = native_status(thread);
                    if !(status == "idle" && task.status == "failed") {
                        task.status = status.into();
                    }
                }
                if task.origin != "rove" {
                    task.origin = "existing".into();
                }
            }
        } else {
            if self.tasks.len() >= MAX_TASKS {
                let removable = self
                    .tasks
                    .values()
                    .filter(|task| task.status == "offline" && !self.hydrated.contains(&task.id))
                    .min_by_key(|task| task.updated_at_ms)
                    .map(|task| task.id.clone());
                if let Some(removable) = removable {
                    self.tasks.remove(&removable);
                    self.image_refs.remove(&removable);
                } else {
                    return Err(
                        "Rove session window is full (32); no existing execution was stopped"
                            .into(),
                    );
                }
            }
            self.tasks.insert(
                id.clone(),
                TaskView {
                    id: id.clone(),
                    subagent: subagent(thread),
                    history_generation: String::new(),
                    runtime_epoch: if loaded {
                        self.epoch.clone()
                    } else {
                        format!("history-{}", self.epoch)
                    },
                    title,
                    workspace,
                    model: thread["model"].as_str().unwrap_or("").into(),
                    status: if loaded {
                        native_status(thread).into()
                    } else {
                        "offline".into()
                    },
                    turn_id: None,
                    items: vec![],
                    requests: vec![],
                    error: None,
                    updated_at_ms: updated,
                    cursor: 0,
                    trimmed: false,
                    origin: if loaded { "existing" } else { "history" }.into(),
                    history_cursor: None,
                    collaboration_mode: None,
                    effort: None,
                    service_tier: None,
                    token_usage: None,
                    goal: None,
                },
            );
        }
        Ok(id)
    }

    pub(super) async fn hydrate(
        &mut self,
        id: &str,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<(), String> {
        let loaded = self.loaded_threads(native).await?.contains(id);
        let result = self
            .call(
                "thread/read",
                json!({"threadId":id,"includeTurns":false}),
                native,
            )
            .await?;
        self.metadata(&result["thread"], loaded)?;
        if loaded {
            let goal = self
                .call("thread/goal/get", json!({"threadId":id}), native)
                .await?;
            if let Some(task) = self.tasks.get_mut(id) {
                task.goal = serde_json::from_value(goal["goal"].clone())
                    .map_err(|error| error.to_string())?;
            }
        }
        if !loaded {
            if let Some(task) = self.tasks.get_mut(id) {
                task.items.clear();
                task.requests.clear();
            }
        }
        if loaded {
            self.subscribe_existing(id, native).await?;
        }
        let page = self.history_items(id, None, native).await?;
        if let Some(task) = self.tasks.get_mut(id) {
            let live = std::mem::take(&mut task.items);
            task.items =
                serde_json::from_value(page["items"].clone()).map_err(|error| error.to_string())?;
            for item in live {
                if let Some(saved) = task.items.iter_mut().find(|saved| saved.id == item.id) {
                    if item.status == "completed" || saved.status != "completed" {
                        *saved = item;
                    }
                } else {
                    task.items.push(item);
                }
            }
            task.history_cursor = page["next_cursor"].as_str().map(str::to_owned);
            task.trimmed = task.history_cursor.is_some();
            bound(task);
        }
        if loaded {
            let cursor = self.tasks.get(id).map(|task| task.cursor);
            let turns = self
                .call(
                    "thread/turns/list",
                    json!({"threadId":id,"limit":1,"itemsView":"notLoaded","sortDirection":"desc"}),
                    native,
                )
                .await?;
            if let Some(turn) = turns["data"].as_array().and_then(|turns| turns.first()) {
                if let Some(task) = self
                    .tasks
                    .get_mut(id)
                    .filter(|task| Some(task.cursor) == cursor)
                {
                    if turn["status"] == "inProgress" {
                        task.turn_id = turn["id"].as_str().map(str::to_owned);
                    } else if turn["status"] == "failed"
                        && matches!(task.status.as_str(), "idle" | "failed")
                    {
                        task.turn_id = turn["id"].as_str().map(str::to_owned);
                        task.status = "failed".into();
                        if let Some(error) = super::projection::diagnostic(&turn["error"]) {
                            task.error = Some(error);
                        }
                    }
                }
            }
        }
        self.hydrated.insert(id.into());
        self.checkpoint(id).await?;
        Ok(())
    }

    async fn subscribe_existing(
        &mut self,
        id: &str,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<(), String> {
        if self.subscriptions.contains(id) {
            return Ok(());
        }
        let result = self
            .call(
                "thread/resume",
                json!({"threadId":id,"excludeTurns":true}),
                native,
            )
            .await?;
        self.metadata(&result["thread"], true)?;
        if let Some(task) = self.tasks.get_mut(id) {
            task.model = result["model"].as_str().unwrap_or("").into();
            task.effort = result["reasoningEffort"].as_str().map(str::to_owned);
            task.service_tier = result["serviceTier"].as_str().map(str::to_owned);
            task.collaboration_mode = result["collaborationMode"]["mode"]
                .as_str()
                .map(str::to_owned);
            if task.status != "failed" {
                task.error = None;
            }
            for turn in result["thread"]["turns"].as_array().into_iter().flatten() {
                if turn["status"] == "inProgress" {
                    task.turn_id = turn["id"].as_str().map(str::to_owned);
                }
                for item in turn["items"].as_array().into_iter().flatten() {
                    if let Some(item) = project_item(item, turn["status"] != "inProgress") {
                        self.image_refs
                            .entry(id.to_owned())
                            .or_default()
                            .observe(&item);
                        task.items.push(item);
                    }
                }
            }
            bound(task);
        }
        self.subscriptions.insert(id.into());
        if self.tasks.get(id).is_some_and(|t| t.status == "running") {
            let turns = self
                .call(
                    "thread/turns/list",
                    json!({"threadId":id,"limit":1,"itemsView":"notLoaded"}),
                    native,
                )
                .await;
            if let Ok(turns) = turns
                && let Some(turn) = turns["data"].as_array().and_then(|rows| rows.first())
                && turn["status"] == "inProgress"
                && let Some(turn) = turn["id"].as_str()
                && let Some(task) = self.tasks.get_mut(id)
                && task.status == "running"
                && task.turn_id.as_deref().is_none_or(|t| t == turn)
            {
                task.turn_id = Some(turn.to_owned());
                if let Ok(page) = self
                    .call(
                        "thread/items/list",
                        json!({"threadId":id,"limit":24,"sortDirection":"desc"}),
                        native,
                    )
                    .await
                {
                    self.restore_questions(id, turn, &page).await?;
                }
            }
        }
        Ok(())
    }

    pub(super) async fn history_items(
        &mut self,
        id: &str,
        cursor: Option<String>,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<Value, String> {
        if !self.shared {
            return Err("History paging requires the shared native engine".into());
        }
        if cursor.as_ref().is_some_and(|cursor| cursor.len() > 2048) {
            return Err("Invalid history cursor".into());
        }
        let page = self
            .call(
                "thread/items/list",
                json!({"threadId":id,"limit":24,"sortDirection":"desc","cursor":cursor}),
                native,
            )
            .await?;
        let mut items = Vec::new();
        for entry in page["data"]
            .as_array()
            .ok_or("Invalid native item page")?
            .iter()
            .rev()
            .take(24)
        {
            let mut item = entry["item"].clone();
            self.prepare_native_item(id, &mut item).await;
            if let Some(item) = project_item(&item, entry["completedAtMs"].is_number()) {
                if self.tasks.contains_key(id) {
                    self.image_refs
                        .entry(id.to_owned())
                        .or_default()
                        .observe(&item);
                }
                items.push(item);
            }
        }
        Ok(json!({"items":items,"next_cursor":page["nextCursor"]}))
    }

    pub(super) async fn history_page(
        &mut self,
        cursor: Option<String>,
        search: Option<String>,
        archived: bool,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<Value, String> {
        if !self.shared {
            return Err("Native history requires the shared Codex engine".into());
        }
        if cursor.as_ref().is_some_and(|cursor| cursor.len() > 2048)
            || search.as_ref().is_some_and(|search| search.len() > 256)
        {
            return Err("History search input too long".into());
        }
        let page = self.call("thread/list", json!({"limit":32,"cursor":cursor,"searchTerm":search,"sortKey":"updated_at","useStateDbOnly":true,"archived":archived,
            "sourceKinds":["cli","vscode","appServer","subAgentThreadSpawn"]}), native).await?;
        let mut items = Vec::new();
        for thread in page["data"].as_array().into_iter().flatten() {
            let id = thread["id"].as_str().unwrap_or("");
            if let Some(task) = self.tasks.get(id).filter(|task| {
                live_epoch(&self.epoch, &task.runtime_epoch) && task.status != "offline"
            }) {
                items
                    .push(serde_json::to_value(task.summary()).map_err(|error| error.to_string())?);
            } else {
                items.push(json!({"id":id,"subagent":subagent(thread),"title":thread["name"].as_str().unwrap_or(thread["preview"].as_str().unwrap_or("Codex 会话")).chars().take(100).collect::<String>(),"workspace":{"name":std::path::Path::new(thread["cwd"].as_str().unwrap_or("")).file_name().and_then(|name|name.to_str()).unwrap_or("工作区"),"path":thread["cwd"],"id":thread["cwd"]},"status":if archived {"archived"}else{"offline"},"origin":"history","model":"","pending_count":0,"updated_at_ms":thread["updatedAt"].as_i64().unwrap_or(0)*1000,"runtime_epoch":""}));
            }
        }
        Ok(json!({"items":items,"next_cursor":page["nextCursor"]}))
    }
}
