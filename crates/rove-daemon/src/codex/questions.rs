use super::{Actor, CodexError};
use rove_core::workbench::HumanRequest;
use serde_json::{Value, json};

const START: &str = "<send_user_message_question_reply>";
const END: &str = "</send_user_message_question_reply>";

pub(super) fn replies(item: &Value) -> Vec<Value> {
    if item["type"] != "userMessage" {
        return Vec::new();
    }
    item["content"]
        .as_array()
        .into_iter()
        .flatten()
        .take(16)
        .filter_map(|part| {
            part["text"]
                .as_str()?
                .trim()
                .strip_prefix(START)?
                .strip_suffix(END)
        })
        .filter(|json| json.len() <= 65536)
        .filter_map(|s| serde_json::from_str::<Vec<Value>>(s).ok())
        .flatten()
        .take(32)
        .collect()
}

pub(super) fn question(item: &Value, turn: &str) -> Option<HumanRequest> {
    if item["type"] != "agentMessage" || turn.is_empty() {
        return None;
    }
    let call = item["id"].as_str()?;
    let raw = item["questions"].as_array()?;
    if raw.is_empty() || raw.len() > 32 || call.is_empty() || call.len() > 256 {
        return None;
    }
    let mut rows = Vec::new();
    for (index, q) in raw.iter().enumerate() {
        let title = q["title"].as_str()?;
        if title.trim().is_empty() || title.len() > 8192 || q["isSecret"] == true {
            return None;
        }
        let mut options = Vec::new();
        if let Some(values) = q["options"].as_array() {
            if values.len() > 64 {
                return None;
            }
            for opt in values {
                options.push(json!({"label":opt.as_str()?}));
            }
        }
        let key = json!(["request_user_input_async", call, index]).to_string();
        rows.push(json!({"id":key,"question":title,"options":options,"isOther":true}));
    }
    Some(HumanRequest {
        id: format!(
            "async:{}",
            crate::identity::hash(&json!([turn, call]).to_string())
        ),
        native_id: Value::Null,
        kind: "question".into(),
        item_id: call.into(),
        turn_id: turn.into(),
        command: None,
        cwd: None,
        reason: String::new(),
        scope: None,
        questions: Value::Array(rows),
        status: "open".into(),
        command_id: None,
        permissions: Value::Null,
    })
}

pub(super) fn answer(request: &HumanRequest, result: &Value) -> Result<String, CodexError> {
    let rows = request
        .questions
        .as_array()
        .ok_or_else(|| CodexError::Invalid("无效的问题".into()))?;
    let answers=rows.iter().map(|row|{
        let id=row["id"].as_str().unwrap_or_default();
        json!({"questionItemId":id,"question":row["question"],"answer":result["answers"][id]["answers"][0]})
    }).collect::<Vec<_>>();
    let text = json!(answers)
        .to_string()
        .replace('<', "\\u003c")
        .replace('>', "\\u003e");
    if text.len() > 16384 {
        return Err(CodexError::Invalid("回答过长".into()));
    }
    Ok(format!("{START}\n{text}\n{END}"))
}

fn remove_answers(request: &mut HumanRequest, answers: &[Value]) -> bool {
    if !request.id.starts_with("async:") {
        return false;
    }
    let Some(rows) = request.questions.as_array_mut() else {
        return false;
    };
    let before = rows.len();
    rows.retain(|q| {
        !answers.iter().any(|a| {
            // Desktop may flatten the displayed multi-line title in its reply.
            a["questionItemId"] == q["id"]
                && a["answer"].is_string()
                && a["question"]
                    .as_str()
                    .zip(q["question"].as_str())
                    .is_some_and(|(sent, original)| {
                        sent.split_whitespace().eq(original.split_whitespace())
                    })
        })
    });
    rows.len() != before
}

impl Actor {
    pub(super) async fn async_input(
        &mut self,
        id: &str,
        turn: &str,
        item: &Value,
    ) -> Result<(), String> {
        let Some(task) = self.tasks.get_mut(id) else {
            return Ok(());
        };
        if turn.is_empty() || task.turn_id.as_deref().is_some_and(|t| t != turn) {
            return Ok(());
        }
        if let Some(request) = question(item, turn) {
            if task.status != "running" {
                return Ok(());
            }
            return self.add_request(id, request).await;
        }
        let answers = replies(item);
        self.apply_answers(id, turn, &answers).await
    }

    async fn apply_answers(
        &mut self,
        id: &str,
        turn: &str,
        answers: &[Value],
    ) -> Result<(), String> {
        let Some(task) = self.tasks.get_mut(id) else {
            return Ok(());
        };
        if answers.is_empty() || task.turn_id.as_deref().is_some_and(|t| t != turn) {
            return Ok(());
        }
        let mut resolved = Vec::new();
        let mut changed = false;
        for request in &mut task.requests {
            if request.turn_id == turn && remove_answers(request, answers) {
                changed = true;
                if request.questions.as_array().is_some_and(Vec::is_empty) {
                    resolved.push(request.id.clone());
                }
            }
        }
        if changed {
            task.requests.retain(|r| !resolved.contains(&r.id));
            for key in resolved {
                self.notice(id, "attention", "resolved", &key).await?;
            }
            self.publish_state(id);
        }
        Ok(())
    }

    // Reconcile only the latest page of the live turn. Never re-open historical questions.
    pub(super) async fn restore_questions(
        &mut self,
        id: &str,
        turn: &str,
        page: &Value,
    ) -> Result<(), String> {
        let Some(entries) = page["data"].as_array() else {
            return Ok(());
        };
        let items = entries
            .iter()
            .take(24)
            .filter(|entry| entry["turnId"] == turn && entry["completedAtMs"].is_number())
            .map(|entry| &entry["item"]);
        let answered: Vec<_> = items.clone().flat_map(replies).collect();
        // A live request can already exist when the history page catches up.
        self.apply_answers(id, turn, &answered).await?;
        for item in items {
            if let Some(mut request) = question(item, turn) {
                remove_answers(&mut request, &answered);
                if request
                    .questions
                    .as_array()
                    .is_some_and(|qs| !qs.is_empty())
                {
                    let Some(task) = self.tasks.get(id) else {
                        return Ok(());
                    };
                    if task.status != "running" || task.turn_id.as_deref() != Some(turn) {
                        return Ok(());
                    }
                    self.add_request(id, request).await?;
                }
            }
        }
        Ok(())
    }
}
