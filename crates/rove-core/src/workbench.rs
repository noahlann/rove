use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum MessageInput {
    Text { text: String },
    Image { file_id: String },
    Audio { file_id: String },
    File { file_id: String },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum MessageContent {
    Text { text: String },
    Image { source: String },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileChange {
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub move_path: Option<String>,
    pub kind: String,
    pub diff: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThreadGoal {
    pub objective: String,
    pub status: String,
    pub token_budget: Option<i64>,
    pub tokens_used: i64,
    pub time_used_seconds: i64,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Workspace {
    pub id: String,
    pub name: String,
    pub path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkItem {
    pub id: String,
    pub kind: String,
    pub text: String,
    pub status: String,
    pub command: Option<String>,
    pub cwd: Option<String>,
    pub exit_code: Option<i64>,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub content: Vec<MessageContent>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub changes: Vec<FileChange>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HumanRequest {
    pub id: String,
    pub native_id: serde_json::Value,
    pub kind: String,
    pub item_id: String,
    pub turn_id: String,
    pub command: Option<String>,
    pub cwd: Option<String>,
    pub reason: String,
    pub scope: Option<String>,
    pub questions: serde_json::Value,
    pub status: String,
    pub command_id: Option<String>,
    #[serde(default)]
    pub permissions: serde_json::Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TokenCounts {
    pub input_tokens: u64,
    pub cached_input_tokens: u64,
    pub output_tokens: u64,
    pub reasoning_output_tokens: u64,
    pub total_tokens: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TokenUsage {
    pub total: TokenCounts,
    pub last: TokenCounts,
    pub model_context_window: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Subagent {
    pub parent_id: String,
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TaskView {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent: Option<Subagent>,
    #[serde(default)]
    pub history_generation: String,
    pub runtime_epoch: String,
    pub title: String,
    pub workspace: Workspace,
    pub model: String,
    pub status: String,
    pub turn_id: Option<String>,
    pub items: Vec<WorkItem>,
    pub requests: Vec<HumanRequest>,
    pub error: Option<String>,
    pub updated_at_ms: i64,
    #[serde(with = "crate::sequence")]
    pub cursor: u64,
    #[serde(default)]
    pub trimmed: bool,
    #[serde(default)]
    pub origin: String,
    #[serde(default)]
    pub history_cursor: Option<String>,
    #[serde(default)]
    pub collaboration_mode: Option<String>,
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub service_tier: Option<String>,
    #[serde(default)]
    pub token_usage: Option<TokenUsage>,
    #[serde(default)]
    pub goal: Option<ThreadGoal>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TaskSummary {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent: Option<Subagent>,
    #[serde(default)]
    pub history_generation: String,
    pub runtime_epoch: String,
    pub title: String,
    pub workspace: Workspace,
    pub model: String,
    pub status: String,
    pub pending_count: usize,
    pub updated_at_ms: i64,
    #[serde(default)]
    pub origin: String,
}

impl TaskView {
    pub fn summary(&self) -> TaskSummary {
        TaskSummary {
            id: self.id.clone(),
            subagent: self.subagent.clone(),
            history_generation: self.history_generation.clone(),
            runtime_epoch: self.runtime_epoch.clone(),
            title: self.title.clone(),
            workspace: self.workspace.clone(),
            model: self.model.clone(),
            status: self.status.clone(),
            pending_count: if matches!(self.status.as_str(), "offline" | "archived") {
                0
            } else {
                self.requests
                    .iter()
                    .filter(|request| matches!(request.status.as_str(), "open" | "sending"))
                    .count()
            },
            updated_at_ms: self.updated_at_ms,
            origin: self.origin.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkReceipt {
    pub command_id: String,
    pub task_id: Option<String>,
    pub status: String,
    pub message: Option<String>,
}
