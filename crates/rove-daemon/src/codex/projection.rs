use super::{Actor, CodexError, WorkCommand, write_native};
use rove_core::workbench::{
    FileChange, HumanRequest, MessageContent, TaskView, WorkItem, WorkReceipt,
};
use serde_json::{Value, json};

const MAX_ITEM_TEXT: usize = 16 * 1024;
const MAX_VIEW_TEXT: usize = 128 * 1024;

pub(super) fn chunks(text: &str, limit: usize) -> Vec<&str> {
    let mut rest = text;
    let mut result = Vec::new();
    while !rest.is_empty() {
        let mut end = rest.len().min(limit);
        while !rest.is_char_boundary(end) {
            end -= 1;
        }
        result.push(&rest[..end]);
        rest = &rest[end..];
    }
    result
}

fn tail(text: &str, limit: usize) -> String {
    let mut start = text.len().saturating_sub(limit);
    while !text.is_char_boundary(start) {
        start += 1;
    }
    text[start..].to_owned()
}

pub(super) fn diagnostic(error: &Value) -> Option<String> {
    let mut parts = Vec::new();
    for text in [
        error.as_str(),
        error["message"].as_str(),
        error["additionalDetails"].as_str(),
    ]
    .into_iter()
    .flatten()
    .filter(|s| !s.trim().is_empty())
    {
        parts.push(text.to_owned());
    }
    if !error["codexErrorInfo"].is_null() {
        parts.push(error["codexErrorInfo"].to_string());
    }
    if parts.is_empty() && error.as_object().is_some_and(|object| !object.is_empty()) {
        parts.push(error.to_string());
    }
    (!parts.is_empty()).then(|| tail(&parts.join("\n"), MAX_ITEM_TEXT))
}

pub(super) fn project_item(value: &Value, completed: bool) -> Option<WorkItem> {
    let kind = value["type"].as_str()?;
    let mut content = Vec::new();
    let mut changes = Vec::new();
    let mut rich_bytes = 0;
    let mut rich_truncated = false;
    if matches!(kind, "mcpToolCall" | "dynamicToolCall") {
        for (label, field) in [
            ("Arguments", &value["arguments"]),
            ("Native error", &value["error"]),
        ] {
            if !field.is_null() {
                let encoded = serde_json::to_string_pretty(field).unwrap_or_default();
                let text = tail(&encoded, 4096);
                rich_truncated |= encoded.len() != text.len();
                let text = format!("{label}:\n{text}");
                rich_bytes += text.len();
                content.push(MessageContent::Text { text });
            }
        }
    }
    if let Some(parts) = value["content"]
        .as_array()
        .filter(|_| kind == "userMessage")
    {
        for part in parts.iter().take(16) {
            if let Some(text) = part["text"].as_str() {
                let kept = tail(text, MAX_ITEM_TEXT.saturating_sub(rich_bytes));
                rich_truncated |= kept.len() != text.len();
                rich_bytes += kept.len();
                content.push(MessageContent::Text { text: kept });
            } else if matches!(part["type"].as_str(), Some("audio" | "localAudio")) {
                content.push(MessageContent::Text {
                    text: "[语音消息]".into(),
                });
            } else if let Some(source) = part["path"]
                .as_str()
                .or_else(|| part["url"].as_str())
                .filter(|_| matches!(part["type"].as_str(), Some("image" | "localImage")))
            {
                if source.len() <= 2048 && rich_bytes + source.len() <= MAX_ITEM_TEXT {
                    rich_bytes += source.len();
                    content.push(MessageContent::Image {
                        source: source.into(),
                    });
                } else {
                    rich_truncated = true;
                }
            }
        }
        rich_truncated |= parts.len() > 16;
    }
    if kind == "fileChange" {
        rich_truncated |= value["changes"]
            .as_array()
            .is_some_and(|changes| changes.len() > 32);
        for change in value["changes"].as_array().into_iter().flatten().take(32) {
            let path = tail(change["path"].as_str().unwrap_or(""), 1024);
            let move_path = change["kind"]["move_path"]
                .as_str()
                .map(|path| tail(path, 1024));
            let metadata_bytes = path.len() + move_path.as_ref().map_or(0, String::len);
            if rich_bytes + metadata_bytes > MAX_ITEM_TEXT {
                rich_truncated = true;
                break;
            }
            let diff = tail(
                change["diff"].as_str().unwrap_or(""),
                MAX_ITEM_TEXT.saturating_sub(rich_bytes + metadata_bytes),
            );
            rich_truncated |= diff.len() != change["diff"].as_str().unwrap_or("").len();
            rich_bytes += metadata_bytes + diff.len();
            changes.push(FileChange {
                path,
                move_path,
                diff,
                kind: change["kind"]["type"].as_str().unwrap_or("update").into(),
            });
            if rich_bytes >= MAX_ITEM_TEXT {
                rich_truncated = true;
                break;
            }
        }
    }
    if matches!(kind, "imageView" | "imageGeneration") {
        if let Some(source) = value["path"]
            .as_str()
            .or_else(|| value["savedPath"].as_str())
            .filter(|path| path.len() <= 2048)
        {
            content.push(MessageContent::Image {
                source: source.into(),
            });
        }
    }
    for part in value
        .pointer("/result/content")
        .or_else(|| value.get("contentItems"))
        .or_else(|| value.get("output"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .take(16)
    {
        if let Some(text) = part["text"].as_str() {
            let kept = tail(text, MAX_ITEM_TEXT.saturating_sub(rich_bytes));
            rich_truncated |= kept.len() != text.len();
            rich_bytes += kept.len();
            content.push(MessageContent::Text { text: kept });
        } else if let Some(source) = part["source"]
            .as_str()
            .or_else(|| part["image_url"].as_str())
            .or_else(|| part["imageUrl"].as_str())
            .filter(|source| {
                source.len() <= 2048
                    && rich_bytes + source.len() <= MAX_ITEM_TEXT
                    && !source.starts_with("data:")
            })
        {
            rich_bytes += source.len();
            content.push(MessageContent::Image {
                source: source.into(),
            });
        }
    }
    let (role, text) = match kind {
        "userMessage" => (
            "user",
            value["content"]
                .as_array()?
                .iter()
                .filter_map(|part| part["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n"),
        ),
        "agentMessage" => {
            let role = if value["phase"] == "commentary" && !value["questions"].is_array() {
                "progress"
            } else {
                "assistant"
            };
            (role, value["text"].as_str().unwrap_or("").into())
        }
        "commandExecution" => (
            "command",
            value["aggregatedOutput"].as_str().unwrap_or("").into(),
        ),
        "fileChange" => (
            "file",
            value["changes"]
                .as_array()
                .map(|changes| {
                    changes
                        .iter()
                        .map(|change| {
                            format!(
                                "{}\n{}",
                                change["path"].as_str().unwrap_or(""),
                                change["diff"].as_str().unwrap_or("")
                            )
                        })
                        .collect::<Vec<_>>()
                        .join("\n\n")
                })
                .unwrap_or_default(),
        ),
        "plan" => ("plan", value["text"].as_str().unwrap_or("").into()),
        "imageView" | "imageGeneration" => (
            "image",
            value["failure"]["message"].as_str().unwrap_or("").into(),
        ),
        "functionCallOutput" => ("tool", value["output"].as_str().unwrap_or("").into()),
        "enteredReviewMode" | "exitedReviewMode" => {
            ("notice", value["review"].as_str().unwrap_or(kind).into())
        }
        "contextCompaction" => (
            "notice",
            if completed {
                "上下文已压缩"
            } else {
                "正在压缩上下文…"
            }
            .into(),
        ),
        "mcpToolCall" | "dynamicToolCall" | "webSearch" | "collabAgentToolCall" => (
            "tool",
            value["tool"]
                .as_str()
                .or_else(|| value["query"].as_str())
                .unwrap_or(kind)
                .into(),
        ),
        "subAgentActivity" => {
            let action = match value["kind"].as_str() {
                Some("started") => "启动",
                Some("interacted") => "交互",
                Some("interrupted") => "中断",
                Some("completed") => "完成",
                _ => "活动",
            };
            let path = value["agentPath"].as_str().unwrap_or("");
            ("subagent", format!("子 Agent · {action} {path}"))
        }
        // Reasoning content is not a conversation message. Keep only public agent output.
        _ => return None,
    };
    Some(WorkItem {
        id: value["id"].as_str()?.to_owned(),
        kind: role.into(),
        truncated: text.len() > MAX_ITEM_TEXT || rich_truncated,
        text: tail(&text, MAX_ITEM_TEXT),
        status: value["status"]
            .as_str()
            .unwrap_or(if completed { "completed" } else { "running" })
            .into(),
        command: value["command"].as_str().map(|text| tail(text, 4096)),
        cwd: value["cwd"].as_str().map(|text| tail(text, 1024)),
        exit_code: value["exitCode"].as_i64(),
        content,
        changes,
    })
}

pub(super) fn bound(task: &mut TaskView) {
    while task.items.len() > 128 || task.items.iter().map(item_bytes).sum::<usize>() > MAX_VIEW_TEXT
    {
        task.items.remove(0);
        task.trimmed = true;
    }
}

pub(super) fn item_bytes(item: &WorkItem) -> usize {
    item.text.len()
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

pub(super) fn decision_result(
    request: &HumanRequest,
    command: &WorkCommand,
) -> Result<Value, CodexError> {
    if request.kind == "native_only" {
        return Err(CodexError::Conflict(
            "Handle this request on the computer".into(),
        ));
    }
    if request.kind == "permissions" {
        return match command.decision.as_deref() {
            Some("approve") => Ok(json!({"permissions":request.permissions,"scope":"turn"})),
            Some("reject") => Ok(json!({"permissions":{},"scope":"turn"})),
            _ => Err(CodexError::Invalid("Choose approve or reject".into())),
        };
    }
    if request.kind == "question" {
        let answers = command
            .answers
            .as_ref()
            .and_then(Value::as_object)
            .ok_or_else(|| CodexError::Invalid("Answer each question before submitting".into()))?;
        let questions = request
            .questions
            .as_array()
            .ok_or_else(|| CodexError::Invalid("Invalid native question schema".into()))?;
        if answers.len() != questions.len()
            || answers.keys().any(|id| {
                !questions
                    .iter()
                    .any(|question| question["id"].as_str() == Some(id.as_str()))
            })
        {
            return Err(CodexError::Invalid(
                "Answers must match the current questions".into(),
            ));
        }
        for question in request.questions.as_array().into_iter().flatten() {
            let id = question["id"].as_str().unwrap_or("");
            let answer = answers
                .get(id)
                .and_then(|answer| answer["answers"].as_array())
                .filter(|answer| answer.len() == 1)
                .ok_or_else(|| {
                    CodexError::Invalid("Answer each question before submitting".into())
                })?;
            for value in answer {
                let text = value
                    .as_str()
                    .filter(|text| !text.trim().is_empty() && text.len() <= 8192)
                    .ok_or_else(|| CodexError::Invalid("Invalid answer".into()))?;
                if let Some(options) = question["options"].as_array() {
                    if !options.is_empty()
                        && question["isOther"] != true
                        && !options.iter().any(|option| option["label"] == text)
                    {
                        return Err(CodexError::Invalid("Choose an available answer".into()));
                    }
                }
            }
        }
        return Ok(json!({"answers": answers}));
    }
    match command.decision.as_deref() {
        Some("approve") => Ok(json!({"decision":"accept"})),
        Some("reject") => Ok(json!({"decision":"decline"})),
        _ => Err(CodexError::Invalid(
            "Choose approve or reject for this request".into(),
        )),
    }
}

fn request_key(value: &Value) -> String {
    if let Some(id) = value.as_str() {
        format!("s:{id}")
    } else {
        format!("n:{value}")
    }
}

impl Actor {
    pub(super) async fn native_message(&mut self, message: Value) -> Result<(), String> {
        let Some(method) = message["method"].as_str() else {
            return self.rpc_response(message).await;
        };
        let params = &message["params"];
        let id = params["threadId"].as_str().unwrap_or("").to_owned();
        if message.get("id").is_some() {
            return self
                .native_request(&id, method, &message["id"], params)
                .await;
        }
        if method == "thread/started" && self.shared {
            self.metadata(&params["thread"], true)?;
            let id = params["thread"]["id"].as_str().unwrap_or("");
            self.publish_state(id);
            return Ok(());
        }
        if !self.tasks.contains_key(&id) {
            return Ok(());
        }
        match method {
            "thread/tokenUsage/updated" => {
                if let Some(task) = self.tasks.get_mut(&id)
                    && let Ok(usage) = serde_json::from_value(params["tokenUsage"].clone())
                {
                    task.token_usage = Some(usage);
                    self.publish_state(&id);
                }
            }
            "thread/settings/updated" => {
                // A native snapshot supersedes the optimistic values on older in-flight RPCs.
                for pending in self
                    .pending
                    .values_mut()
                    .filter(|p| p.task_id.as_ref() == Some(&id))
                {
                    pending.model = None;
                    pending.effort = None;
                    pending.service_tier = None;
                    pending.collaboration_mode = None;
                }
                if let Some(task) = self.tasks.get_mut(&id) {
                    let settings = &params["threadSettings"];
                    if let Some(tier) = settings.get("serviceTier") {
                        task.service_tier = tier.as_str().map(str::to_owned);
                    }
                    if let Some(mode) = settings["collaborationMode"]["mode"].as_str() {
                        task.collaboration_mode = Some(mode.to_owned());
                    }
                    if let Some(effort) = settings.get("effort").or_else(|| {
                        settings["collaborationMode"]["settings"].get("reasoning_effort")
                    }) {
                        task.effort = effort.as_str().map(str::to_owned);
                    }
                    if let Some(model) = params["threadSettings"]["model"].as_str() {
                        task.model = model.into();
                    }
                }
                self.publish_state(&id);
                self.checkpoint(&id).await?;
            }
            "thread/goal/updated" | "thread/goal/cleared" => {
                if let Some(task) = self.tasks.get_mut(&id) {
                    task.goal = serde_json::from_value(params["goal"].clone())
                        .map_err(|error| error.to_string())?;
                }
                self.publish_state(&id);
                self.checkpoint(&id).await?;
            }
            "turn/plan/updated" | "turn/diff/updated" => {
                let turn = params["turnId"].as_str().unwrap_or("");
                let item = if method == "turn/plan/updated" {
                    let steps = params["plan"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .take(64)
                        .map(|step| {
                            format!(
                                "- [{}] {}",
                                if step["status"] == "completed" {
                                    "x"
                                } else if step["status"] == "inProgress" {
                                    ">"
                                } else {
                                    " "
                                },
                                step["step"].as_str().unwrap_or("")
                            )
                        })
                        .collect::<Vec<_>>()
                        .join("\n");
                    json!({"id":format!("plan-{turn}"),"type":"plan","text":format!("{}\n\n{steps}",params["explanation"].as_str().unwrap_or(""))})
                } else {
                    json!({"id":format!("diff-{turn}"),"type":"fileChange","changes":[{"path":"Turn diff","diff":params["diff"],"kind":{"type":"update"}}]})
                };
                if let Some(item) = project_item(&item, true) {
                    if let Some(task) = self.tasks.get_mut(&id) {
                        if let Some(old) = task.items.iter_mut().find(|old| old.id == item.id) {
                            *old = item.clone();
                        } else {
                            task.items.push(item.clone());
                        }
                        bound(task);
                    }
                    self.publish(&id, json!({"type":"item","item":item}), false);
                    self.checkpoint(&id).await?;
                }
            }
            "thread/reverted" => {
                self.reset_history(&id).await?;
            }
            "thread/name/updated" => {
                if let Some(name) = params["threadName"].as_str()
                    && let Some(task) = self.tasks.get_mut(&id)
                {
                    task.title = name.chars().take(100).collect();
                }
                self.publish_state(&id);
                self.checkpoint(&id).await?;
            }
            "thread/status/changed" => {
                if let Some(task) = self.tasks.get_mut(&id) {
                    task.status = match params["status"]["type"].as_str() {
                        Some("active") => "running",
                        Some("idle") if task.status == "failed" => "failed",
                        Some("idle") => "idle",
                        Some("systemError") => "failed",
                        _ => "offline",
                    }
                    .into();
                }
                self.publish_state(&id);
            }
            "thread/closed" | "thread/archived" => {
                if let Some(task) = self.tasks.get_mut(&id) {
                    task.status = if method == "thread/archived" {
                        "archived"
                    } else {
                        "offline"
                    }
                    .into();
                    task.runtime_epoch = format!("history-{}", task.runtime_epoch);
                    for request in &mut task.requests {
                        request.status = "unavailable".into();
                    }
                }
                self.hydrated.remove(&id);
                self.subscriptions.remove(&id);
                self.publish_state(&id);
                self.checkpoint(&id).await?;
                if method == "thread/archived" {
                    self.tasks.remove(&id);
                    self.image_refs.remove(&id);
                }
            }
            "item/agentMessage/delta" | "item/commandExecution/outputDelta" | "item/plan/delta" => {
                let item_id = params["itemId"].as_str().unwrap_or("").to_owned();
                let delta = params["delta"].as_str().unwrap_or("");
                let missing = self
                    .tasks
                    .get(&id)
                    .is_some_and(|task| !task.items.iter().any(|item| item.id == item_id));
                if missing {
                    let item = WorkItem {
                        id: item_id.clone(),
                        kind: if method == "item/plan/delta" {
                            "plan"
                        } else if method == "item/agentMessage/delta" {
                            "assistant"
                        } else {
                            "command"
                        }
                        .into(),
                        text: String::new(),
                        status: "running".into(),
                        command: None,
                        cwd: None,
                        exit_code: None,
                        truncated: false,
                        content: Vec::new(),
                        changes: Vec::new(),
                    };
                    if let Some(task) = self.tasks.get_mut(&id) {
                        task.items.push(item.clone());
                    }
                    self.publish(&id, json!({"type":"item","item":item}), false);
                }
                if let Some(task) = self.tasks.get_mut(&id) {
                    if let Some(item) = task.items.iter_mut().find(|item| item.id == item_id) {
                        item.text.push_str(delta);
                        if item.text.len() > MAX_ITEM_TEXT {
                            item.text = tail(&item.text, MAX_ITEM_TEXT);
                            item.truncated = true;
                        }
                    }
                    bound(task);
                }
                let pending = self.deltas.entry((id.clone(), item_id)).or_default();
                pending.push_str(delta);
                if pending.len() >= 8192 {
                    self.flush_deltas();
                }
            }
            "item/started" | "item/completed" => {
                self.flush_deltas();
                let mut native_item = params["item"].clone();
                if method == "item/completed"
                    && let Some(turn) = params["turnId"].as_str()
                {
                    self.async_input(&id, turn, &native_item).await?;
                }
                if method == "item/completed"
                    && native_item["type"] == "agentMessage"
                    && !native_item["questions"].is_array()
                    && native_item["phase"] != "commentary"
                    && let (Some(turn), Some(text)) =
                        (params["turnId"].as_str(), native_item["text"].as_str())
                    && !turn.is_empty()
                    && !text.trim().is_empty()
                    && (self.answers.contains_key(&id) || self.answers.len() < super::MAX_TASKS)
                {
                    let end = text.floor_char_boundary(256 * 1024);
                    self.answers.insert(
                        id.clone(),
                        (turn.to_owned(), text[..end].to_owned(), end < text.len()),
                    );
                }
                self.prepare_native_item(&id, &mut native_item).await;
                if let Some(item) = project_item(&native_item, method == "item/completed") {
                    if let Some(task) = self.tasks.get_mut(&id) {
                        self.image_refs
                            .entry(id.clone())
                            .or_default()
                            .observe(&item);
                        if let Some(old) = task.items.iter_mut().find(|old| old.id == item.id) {
                            *old = item.clone();
                        } else {
                            task.items.push(item.clone());
                        }
                        bound(task);
                    }
                    self.publish(&id, json!({"type":"item","item":item}), false);
                    if method == "item/completed" {
                        self.checkpoint(&id).await?;
                    }
                }
            }
            "turn/started" => {
                self.answers.remove(&id);
                if let Some(task) = self.tasks.get_mut(&id) {
                    task.turn_id = params["turn"]["id"].as_str().map(str::to_owned);
                    task.status = "running".into();
                    task.error = None;
                }
                self.publish_state(&id);
                self.checkpoint(&id).await?;
            }
            "turn/completed" => {
                self.flush_deltas();
                if let Some(task) = self.tasks.get_mut(&id) {
                    let same_turn = task.turn_id.as_deref() == params["turn"]["id"].as_str();
                    task.turn_id = params["turn"]["id"].as_str().map(str::to_owned);
                    task.status = match params["turn"]["status"].as_str() {
                        Some("completed") => "idle",
                        Some("interrupted") => "interrupted",
                        _ => "failed",
                    }
                    .into();
                    task.error = diagnostic(&params["turn"]["error"]).or_else(|| {
                        if same_turn && task.status == "failed" {
                            task.error.take()
                        } else {
                            None
                        }
                    });
                    task.requests.clear();
                }
                let kind = self
                    .tasks
                    .get(&id)
                    .map(|task| match task.status.as_str() {
                        "idle" => "completed",
                        "interrupted" => "interrupted",
                        _ => "failed",
                    })
                    .unwrap_or("failed");
                self.notice(&id, kind, kind, params["turn"]["id"].as_str().unwrap_or(""))
                    .await?;
                self.publish_state(&id);
            }
            "serverRequest/resolved" => {
                let key = request_key(&params["requestId"]);
                let command = self.tasks.get_mut(&id).and_then(|task| {
                    let request = task
                        .requests
                        .iter()
                        .find(|request| request.id == key)
                        .cloned();
                    task.requests.retain(|request| request.id != key);
                    request.and_then(|request| request.command_id)
                });
                if let Some(command_id) = command {
                    self.finish(&WorkReceipt {
                        command_id,
                        task_id: Some(id.clone()),
                        status: if self.shared {
                            "native_resolved"
                        } else {
                            "native_accepted"
                        }
                        .into(),
                        message: self
                            .shared
                            .then(|| "原生请求已处理，可能在另一端完成".into()),
                    })
                    .await;
                }
                self.notice(&id, "attention", "resolved", &key).await?;
                self.publish_state(&id);
            }
            "error" => {
                if let Some(task) = self.tasks.get_mut(&id) {
                    if params["turnId"].is_string()
                        && task.turn_id.is_some()
                        && params["turnId"].as_str() != task.turn_id.as_deref()
                    {
                        return Ok(());
                    }
                    task.error =
                        diagnostic(&params["error"]).or_else(|| diagnostic(&params["message"]));
                }
                self.publish_state(&id);
            }
            _ => {}
        }
        Ok(())
    }

    async fn rpc_response(&mut self, message: Value) -> Result<(), String> {
        let Some(rpc_id) = message["id"].as_str() else {
            return Ok(());
        };
        let Some(pending) = self.pending.remove(rpc_id) else {
            return Ok(());
        };
        let mut receipt = WorkReceipt {
            command_id: pending.command_id,
            task_id: pending.task_id.clone(),
            status: "native_accepted".into(),
            message: None,
        };
        if let Some(error) = message.get("error") {
            let text = error["message"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| error.to_string());
            receipt.status = "rejected".into();
            receipt.message = Some(text.clone());
            if let Some(id) = pending.task_id.as_ref() {
                if let Some(task) = self.tasks.get_mut(id) {
                    task.error = Some(text);
                    if pending.kind == "async_answer"
                        && let Some(request) = task
                            .requests
                            .iter_mut()
                            .find(|r| r.command_id.as_ref() == Some(&receipt.command_id))
                    {
                        request.status = "open".into();
                        request.command_id = None;
                    }
                    if pending.kind == "message" && task.status == "starting" {
                        task.status = "idle".into();
                    }
                }
                self.publish_state(id);
                self.checkpoint(id).await?;
            }
        } else if pending.kind == "async_answer" {
            if let Some(id) = pending.task_id.as_deref()
                && let Some(task) = self.tasks.get_mut(id)
                && let Some(index) = task
                    .requests
                    .iter()
                    .position(|r| r.command_id.as_ref() == Some(&receipt.command_id))
            {
                let request = task.requests.remove(index);
                self.notice(id, "attention", "resolved", &request.id)
                    .await?;
                self.publish_state(id);
            }
        } else if pending.kind == "create" {
            let result = &message["result"];
            let id = result["thread"]["id"]
                .as_str()
                .ok_or("Codex returned no thread ID")?
                .to_owned();
            let task = TaskView {
                subagent: super::shared::subagent(&result["thread"]),
                history_generation: String::new(),
                id: id.clone(),
                runtime_epoch: self.epoch.clone(),
                title: "新任务".into(),
                workspace: pending.workspace.ok_or("Missing workspace")?,
                model: result["model"].as_str().unwrap_or("").into(),
                status: "idle".into(),
                turn_id: None,
                items: Vec::new(),
                requests: Vec::new(),
                error: None,
                updated_at_ms: crate::now_ms(),
                cursor: 0,
                trimmed: false,
                origin: "rove".into(),
                history_cursor: None,
                collaboration_mode: result["collaborationMode"]["mode"]
                    .as_str()
                    .map(str::to_owned),
                effort: result["reasoningEffort"].as_str().map(str::to_owned),
                service_tier: result["serviceTier"].as_str().map(str::to_owned),
                token_usage: None,
                goal: None,
            };
            self.tasks.insert(id.clone(), task);
            if self.shared {
                self.subscriptions.insert(id.clone());
                self.hydrated.insert(id.clone());
            }
            receipt.task_id = Some(id.clone());
            self.publish_state(&id);
            self.checkpoint(&id).await?;
        } else if pending.kind == "fork" {
            let id = self.metadata(&message["result"]["thread"], true)?;
            if let Some(task) = self.tasks.get_mut(&id) {
                task.history_generation = format!("fork-{}", receipt.command_id);
                task.model = message["result"]["model"].as_str().unwrap_or("").into();
                task.effort = message["result"]["reasoningEffort"]
                    .as_str()
                    .map(str::to_owned);
                task.service_tier = message["result"]["serviceTier"].as_str().map(str::to_owned);
                task.origin = "rove".into();
            }
            self.subscriptions.insert(id.clone());
            self.hydrated.remove(&id);
            receipt.task_id = Some(id.clone());
            self.checkpoint(&id).await?;
            self.publish_state(&id);
        } else if matches!(pending.kind.as_str(), "goal-set" | "goal-clear") {
            if let Some(id) = pending.task_id.as_ref() {
                if let Some(task) = self.tasks.get_mut(id) {
                    task.goal = serde_json::from_value(message["result"]["goal"].clone())
                        .map_err(|error| error.to_string())?;
                }
                self.publish_state(id);
                self.checkpoint(id).await?;
            }
        } else if pending.kind == "revert" {
            if let Some(id) = pending.task_id.as_ref() {
                self.reset_history(id).await?;
            }
        } else if pending.kind == "rename" {
            if let Some(id) = pending.task_id.as_ref() {
                if let Some(task) = self.tasks.get_mut(id) {
                    task.title = pending
                        .text
                        .as_deref()
                        .unwrap_or("")
                        .trim()
                        .chars()
                        .take(100)
                        .collect();
                }
                self.checkpoint(id).await?;
                self.publish_state(id);
            }
        } else if matches!(pending.kind.as_str(), "archive" | "delete") {
            if let Some(id) = pending.task_id.as_ref() {
                if let Some(task) = self.tasks.get_mut(id) {
                    task.status = "archived".into();
                }
                self.checkpoint(id).await?;
                self.publish_state(id);
                self.tasks.remove(id);
                self.image_refs.remove(id);
                self.hydrated.remove(id);
                self.subscriptions.remove(id);
            }
        } else if pending.kind == "unarchive" {
            if let Some(id) = pending.task_id.as_ref() {
                self.metadata(&message["result"]["thread"], false)?;
                if let Some(task) = self.tasks.get_mut(id) {
                    task.status = "offline".into();
                    task.origin = "history".into();
                }
                self.hydrated.remove(id);
                self.checkpoint(id).await?;
                self.publish_state(id);
            }
        } else if pending.kind == "resume" {
            if let Some(id) = pending.task_id.as_ref() {
                self.metadata(&message["result"]["thread"], true)?;
                if let Some(task) = self.tasks.get_mut(id) {
                    task.model = message["result"]["model"].as_str().unwrap_or("").into();
                    task.effort = message["result"]["reasoningEffort"]
                        .as_str()
                        .map(str::to_owned);
                    task.service_tier =
                        message["result"]["serviceTier"].as_str().map(str::to_owned);
                    task.collaboration_mode = message["result"]["collaborationMode"]["mode"]
                        .as_str()
                        .map(str::to_owned);
                    task.origin = "existing".into();
                    task.runtime_epoch = format!("{}/{}", self.epoch, receipt.command_id);
                }
                self.subscriptions.insert(id.clone());
                self.hydrated.remove(id);
                self.publish_state(id);
                self.checkpoint(id).await?;
            }
        } else if pending.kind == "message" || pending.kind == "settings" {
            if let Some(id) = pending.task_id.as_ref() {
                if let Some(task) = self.tasks.get_mut(id) {
                    if let Some(model) = &pending.model {
                        task.model = model.clone();
                    }
                    if let Some(mode) = &pending.collaboration_mode {
                        task.collaboration_mode = Some(mode.clone());
                    }
                    if let Some(effort) = &pending.effort {
                        task.effort = Some(effort.clone());
                    }
                    if let Some(tier) = &pending.service_tier {
                        task.service_tier = tier.clone();
                    }
                    if pending.kind == "message" && task.status == "starting" {
                        task.turn_id = message["result"]["turn"]["id"].as_str().map(str::to_owned);
                        task.status = "running".into();
                    }
                }
                self.publish_state(id);
                self.checkpoint(id).await?;
            }
        }
        self.finish(&receipt).await;
        for reply in pending.reply {
            let _ = reply.send(Ok(receipt.clone()));
        }
        Ok(())
    }

    async fn native_request(
        &mut self,
        id: &str,
        method: &str,
        native_id: &Value,
        params: &Value,
    ) -> Result<(), String> {
        let mut kind = match method {
            "item/commandExecution/requestApproval" => "command",
            "item/fileChange/requestApproval" => "file",
            "item/tool/requestUserInput" => "question",
            "item/permissions/requestApproval" => "permissions",
            _ => "unsupported",
        };
        if !self.tasks.contains_key(id) && self.shared {
            return Ok(());
        }
        if (kind == "unsupported" || !self.tasks.contains_key(id)) && !self.shared {
            write_native(&mut self.input,&json!({"id":native_id,"error":{"code":-32601,"message":format!("Rove does not support {method} for this execution")}})).await?;
            return Ok(());
        }
        let secret = params["questions"].as_array().is_some_and(|questions| {
            questions
                .iter()
                .any(|question| question["isSecret"] == true)
        });
        if secret && !self.shared {
            write_native(&mut self.input,&json!({"id":native_id,"error":{"code":-32602,"message":"Secret questions require native secure credential handling"}})).await?;
            return Ok(());
        }
        if kind == "unsupported" || secret {
            kind = "native_only";
        }
        let native_only = kind == "native_only";
        let request = HumanRequest {
            id: request_key(native_id),
            native_id: native_id.clone(),
            kind: kind.into(),
            item_id: params["itemId"].as_str().unwrap_or("").into(),
            turn_id: params["turnId"].as_str().unwrap_or("").into(),
            command: (!native_only)
                .then(|| params["command"].as_str().map(str::to_owned))
                .flatten(),
            cwd: params["cwd"].as_str().map(str::to_owned),
            reason: if native_only {
                "请在电脑端处理此请求；Rove 暂不支持该交互。".into()
            } else {
                params["reason"].as_str().unwrap_or("").into()
            },
            scope: params["grantRoot"].as_str().map(str::to_owned),
            questions: if native_only {
                Value::Null
            } else {
                params.get("questions").cloned().unwrap_or(Value::Null)
            },
            status: "open".into(),
            command_id: None,
            permissions: params.get("permissions").cloned().unwrap_or(Value::Null),
        };
        self.add_request(id, request).await
    }

    pub(super) async fn add_request(
        &mut self,
        id: &str,
        request: HumanRequest,
    ) -> Result<(), String> {
        let encoded = serde_json::to_vec(&request).map_err(|error| error.to_string())?;
        let task = self.tasks.get_mut(id).ok_or("Missing native task")?;
        if task.turn_id.is_none() && !request.turn_id.is_empty() {
            task.turn_id = Some(request.turn_id.clone());
        }
        if task.requests.iter().any(|old| old.id == request.id) {
            return Ok(());
        }
        if task.requests.len() >= 32
            || encoded.len() > 16 * 1024
            || serde_json::to_vec(&task.requests)
                .map_err(|error| error.to_string())?
                .len()
                + encoded.len()
                > 64 * 1024
        {
            return Err("Native request collection exceeds its bounded capacity".into());
        }
        let key = request.id.clone();
        task.requests.push(request);
        self.flush_deltas();
        self.notice(id, "attention", "open", &key).await?;
        self.publish_state(id);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_explicit_intermediate_messages_are_progress() {
        let mut msg = json!({"type":"agentMessage","id":"a","text":"working"});
        assert_eq!(project_item(&msg, true).unwrap().kind, "assistant");
        msg["phase"] = json!("commentary");
        assert_eq!(project_item(&msg, true).unwrap().kind, "progress");
        msg["questions"] = json!([{"id":"q"}]);
        assert_eq!(project_item(&msg, true).unwrap().kind, "assistant");
        msg["phase"] = json!("final_answer");
        msg["questions"] = Value::Null;
        assert_eq!(project_item(&msg, true).unwrap().kind, "assistant");
    }

    #[test]
    fn item_projection_keeps_native_command_result_and_utf8_bounds() {
        let item=project_item(&json!({"id":"tool-1","type":"commandExecution","command":"printf test","cwd":"/workspace","status":"completed","exitCode":7,"aggregatedOutput":"输出".repeat(10000)}),true).unwrap();
        assert_eq!(item.exit_code, Some(7));
        assert!(item.truncated);
        assert!(item.text.len() <= MAX_ITEM_TEXT);
        assert!(item.text.ends_with("输出"));
        assert!(
            project_item(
                &json!({"id":"private","type":"reasoning","content":["internal"]}),
                true
            )
            .is_none()
        );
    }
    #[test]
    fn request_identity_does_not_merge_numeric_and_string_ids() {
        assert_ne!(request_key(&json!(1)), request_key(&json!("1")));
        assert_eq!(chunks("你好世界", 4).concat(), "你好世界");
    }

    #[test]
    fn rich_projection_preserves_image_order_and_typed_file_changes() {
        let item = project_item(&json!({"id":"user","type":"userMessage","content":[{"type":"text","text":"Before"},{"type":"localImage","path":"/workspace/a.png"},{"type":"text","text":"After"}]}), true).unwrap();
        assert!(
            matches!(&item.content[1], MessageContent::Image { source } if source == "/workspace/a.png")
        );
        assert!(matches!(&item.content[2], MessageContent::Text { text } if text == "After"));
        let diff = project_item(&json!({"id":"patch","type":"fileChange","changes":[{"path":"a.rs","kind":{"type":"add"},"diff":"+fn main() {}"}]}), true).unwrap();
        assert_eq!(diff.changes[0].kind, "add");
        assert_eq!(diff.changes[0].path, "a.rs");
        let image = project_item(&json!({"id":"img","type":"imageGeneration","savedPath":"/workspace/output.png","status":"completed"}), true).unwrap();
        assert_eq!(image.kind, "image");
        assert_eq!(image.content.len(), 1);
        let tool = project_item(&json!({"id":"tool","type":"functionCallOutput","output":[{"type":"text","text":"Result"},{"type":"image","source":"artifact:123"}]}), true).unwrap();
        assert_eq!(tool.content.len(), 2);
    }

    #[test]
    fn answers_match_native_question_identity_and_allowed_choices() {
        let mut request = HumanRequest {
            id: "n:1".into(),
            native_id: json!(1),
            kind: "question".into(),
            item_id: "item".into(),
            turn_id: "turn".into(),
            command: None,
            cwd: None,
            reason: String::new(),
            scope: None,
            questions: json!([{"id":"choice","options":[{"label":"A"},{"label":"B"}],"isOther":false}]),
            status: "open".into(),
            command_id: None,
            permissions: Value::Null,
        };
        let mut command = WorkCommand {
            attachments: Vec::new(),
            history_generation: None,
            command_id: "answer".into(),
            runtime_epoch: None,
            workspace_id: None,
            text: None,
            turn_id: None,
            decision: None,
            answers: Some(json!({"choice":{"answers":["A"]}})),
            model: None,
            effort: None,
            fast: None,
            input: Vec::new(),
            collaboration_mode: None,
            goal: None,
        };
        assert!(decision_result(&request, &command).is_ok());
        for invalid in [
            json!({"choice":{"answers":["C"]}}),
            json!({"choice":{"answers":["A","B"]}}),
            json!({"choice":{"answers":["A"]},"extra":{"answers":["B"]}}),
        ] {
            command.answers = Some(invalid);
            assert!(decision_result(&request, &command).is_err());
        }
        request.questions = json!([{"id":"choice","options":[]}]);
        command.answers = Some(json!({"choice":{"answers":["free text"]}}));
        assert!(decision_result(&request, &command).is_ok());
    }
}
