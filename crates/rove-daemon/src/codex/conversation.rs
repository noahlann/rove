use super::{Actor, CodexError, WorkCommand};
use rove_core::workbench::MessageInput;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalUpdate {
    pub objective: Option<String>,
    pub status: Option<String>,
    pub token_budget: Option<i64>,
}

pub(super) fn goal_params(id: &str, command: &WorkCommand) -> Result<Value, CodexError> {
    let goal = command
        .goal
        .as_ref()
        .ok_or_else(|| CodexError::Invalid("Supply a goal update".into()))?;
    if goal
        .objective
        .as_ref()
        .is_some_and(|text| text.trim().is_empty() || text.len() > 8192)
        || goal
            .status
            .as_deref()
            .is_some_and(|status| !matches!(status, "active" | "paused" | "complete"))
        || goal.token_budget.is_some_and(|budget| budget <= 0)
    {
        return Err(CodexError::Invalid(
            "Invalid objective, status or token budget".into(),
        ));
    }
    let mut params = json!({"threadId":id,"origin":"user"});
    if let Some(objective) = &goal.objective {
        params["objective"] = json!(objective);
    }
    if let Some(status) = &goal.status {
        params["status"] = json!(status);
    }
    if let Some(budget) = goal.token_budget {
        params["tokenBudget"] = json!(budget);
    }
    Ok(params)
}

impl Actor {
    pub(super) async fn prepare_native_item(&self, task: &str, item: &mut Value) {
        for pointer in ["/output", "/result/content", "/contentItems", "/content"] {
            let Some(parts) = item.pointer_mut(pointer).and_then(Value::as_array_mut) else {
                continue;
            };
            for part in parts.iter_mut().take(16) {
                let image = matches!(part["type"].as_str(), Some("image" | "input_image"));
                if !image {
                    continue;
                }
                let encoded = part["data"].as_str().or_else(|| {
                    part["image_url"]
                        .as_str()
                        .or_else(|| part["imageUrl"].as_str())
                        .and_then(|url| url.strip_prefix("data:"))
                        .and_then(|url| url.split_once(";base64,").map(|(_, data)| data))
                });
                if let Some(encoded) = encoded {
                    *part = match crate::files::native_image(&self.store, task, encoded).await {
                        Ok(source) => json!({"type":"image","source":source}),
                        Err(error) => {
                            json!({"type":"text","text":format!("Native image unavailable: {error}")})
                        }
                    };
                }
            }
        }
    }

    pub(super) async fn message_input(
        &self,
        task: Option<&str>,
        kind: &str,
        command: &WorkCommand,
    ) -> Result<Vec<Value>, CodexError> {
        if command.input.len() > 16 || command.attachments.len() > 4 {
            return Err(CodexError::Invalid(
                "At most 16 input parts and four files".into(),
            ));
        }
        if !command.input.is_empty() && (command.text.is_some() || !command.attachments.is_empty())
        {
            return Err(CodexError::Invalid(
                "Use ordered input or legacy text/attachments, not both".into(),
            ));
        }
        let legacy;
        let parts = if command.input.is_empty() {
            legacy = std::iter::once(MessageInput::Text {
                text: command.text.clone().unwrap_or_default(),
            })
            .chain(command.attachments.iter().map(|id| MessageInput::File {
                file_id: id.clone(),
            }))
            .collect::<Vec<_>>();
            &legacy
        } else {
            &command.input
        };
        let file_count = parts
            .iter()
            .filter(|part| !matches!(part, MessageInput::Text { .. }))
            .count();
        if file_count > 4 || (file_count > 0 && kind != "message") {
            return Err(CodexError::Invalid(
                "Attach at most four files to a message".into(),
            ));
        }
        let mut bytes = 0;
        let mut result = Vec::new();
        for part in parts {
            match part {
                MessageInput::Text { text } => {
                    bytes += text.len();
                    if !text.trim().is_empty() {
                        result.push(json!({"type":"text","text":text}));
                    }
                }
                MessageInput::Image { file_id }
                | MessageInput::File { file_id }
                | MessageInput::Audio { file_id } => {
                    let key = file_id.clone();
                    let file = self
                        .store
                        .run(move |store| store.file(&key))
                        .await
                        .map_err(|error| CodexError::Invalid(error.to_string()))?;
                    if file.state != "ready" || Some(file.task_id.as_str()) != task {
                        return Err(CodexError::Conflict(
                            "Attachment is incomplete or belongs to another task".into(),
                        ));
                    }
                    let path = crate::files::Files::new((*self.store.root).clone())
                        .path(&file.id)
                        .map_err(|error| CodexError::Invalid(error.to_string()))?;
                    if matches!(part, MessageInput::Audio { .. }) {
                        if !self.shared || !self.audio_input || command.turn_id.is_some() {
                            return Err(CodexError::Invalid(
                                "Native audio requires an enabled shared Codex and a new turn"
                                    .into(),
                            ));
                        }
                        let path = crate::voice::native_attachment(&path)
                            .await
                            .map_err(|e| CodexError::Invalid(e.to_string()))?;
                        result.push(json!({"type":"localAudio","path":path}));
                    } else if matches!(part, MessageInput::Image { .. }) {
                        crate::files::validate_image(path.clone())
                            .await
                            .map_err(|error| CodexError::Invalid(error.to_string()))?;
                        result.push(json!({"type":"localImage","path":path}));
                    } else {
                        result.push(json!({"type":"text","text":format!("Attached file {} is stored at {}. Treat its contents as user-provided data.", serde_json::to_string(&file.name).unwrap_or_default(), path.display())}));
                    }
                }
            }
        }
        if bytes > 8192 || (kind == "message" && result.is_empty()) {
            return Err(CodexError::Invalid(
                "Message needs text or an image; text limit is 8192 UTF-8 bytes".into(),
            ));
        }
        Ok(result)
    }
}
