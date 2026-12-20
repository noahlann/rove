use super::{Actor, CodexError, Update, WorkReceipt, Workspace, live_epoch};
use rove_store::WebNotification;
use serde_json::{Value, json};
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio::sync::mpsc;
pub(super) fn validate_model(model: &str) -> Result<(), CodexError> {
    if model.trim().is_empty() || model.len() > 128 {
        return Err(CodexError::Invalid(
            "Model identifier must contain 1-128 UTF-8 bytes".into(),
        ));
    }
    Ok(())
}

pub(super) fn catalog_model(model: &Value) -> Value {
    let fast = model["serviceTiers"]
        .as_array()
        .into_iter()
        .flatten()
        .find_map(|tier| {
            let id = tier["id"].as_str()?;
            let named_fast = tier["name"]
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case("fast"));
            (matches!(id, "fast" | "priority") || named_fast).then_some(id)
        })
        .or_else(|| {
            model["additionalSpeedTiers"]
                .as_array()?
                .iter()
                .filter_map(Value::as_str)
                .find(|id| matches!(*id, "fast" | "priority"))
        })
        .filter(|id| !id.is_empty() && id.len() <= 64);
    json!({
        "id":model["model"], "name":model["displayName"], "default":model["isDefault"],
        "efforts":model["supportedReasoningEfforts"], "default_effort":model["defaultReasoningEffort"],
        "fast_tier":fast, "default_tier":model["defaultServiceTier"]
    })
}

impl Actor {
    pub(super) async fn reset_history(&mut self, id: &str) -> Result<(), String> {
        self.deltas.retain(|(task, _), _| task != id);
        if let Some(task) = self.tasks.get_mut(id) {
            let generation = crate::identity::secret(16).map_err(|error| error.to_string())?;
            task.history_generation = generation.clone();
            self.image_refs.remove(id);
            task.runtime_epoch = format!("{}/history-{generation}", self.epoch);
            task.items.clear();
            task.requests.clear();
            task.turn_id = None;
            task.error = None;
            task.history_cursor = None;
            task.trimmed = false;
            task.status = "idle".into();
        }
        self.hydrated.remove(id);
        self.checkpoint(id).await?;
        self.notice(id, "interrupted", "obsolete", "history-replaced")
            .await?;
        self.publish_state(id);
        let frame = json!({"type":"resync_required","code":"history_changed"})
            .to_string()
            .into();
        let _ = self.updates.send(Arc::new(Update {
            task_id: id.into(),
            summary: false,
            summary_frame: None,
            frame,
        }));
        Ok(())
    }
    pub(super) fn current_receipt(&self, mut receipt: WorkReceipt) -> WorkReceipt {
        let in_flight = self
            .pending
            .values()
            .any(|pending| pending.command_id == receipt.command_id)
            || self.tasks.values().any(|task| {
                live_epoch(&self.epoch, &task.runtime_epoch)
                    && task.status != "offline"
                    && task.requests.iter().any(|request| {
                        request.status == "sending"
                            && request.command_id.as_deref() == Some(receipt.command_id.as_str())
                    })
            });
        if receipt.status == "dispatching" && !in_flight {
            receipt.status = "uncertain".into();
        }
        receipt
    }

    pub(super) fn overview_value(&self) -> Value {
        let mut tasks = self
            .tasks
            .values()
            .map(|task| task.summary())
            .collect::<Vec<_>>();
        tasks.sort_by_key(|task| std::cmp::Reverse(task.updated_at_ms));
        let attention=self.tasks.values().filter(|task|task.status!="offline").flat_map(|task|task.requests.iter().map(move |request|json!({"task_id":task.id,"runtime_epoch":task.runtime_epoch,"title":task.title,"workspace":task.workspace.name,"request_id":request.id,"kind":request.kind,"status":request.status}))).collect::<Vec<_>>();
        json!({"type":"overview","connected":self.diagnostic.is_none(),"tasks":tasks,"attention":attention})
    }

    pub(super) async fn catalog_value(
        &mut self,
        native: &mut mpsc::Receiver<Result<Value, String>>,
    ) -> Result<Value, String> {
        let mut error = None;
        if self.diagnostic.is_none()
            && self
                .models_at
                .is_none_or(|at| at.elapsed() > Duration::from_secs(300))
        {
            match self
                .call(
                    "model/list",
                    json!({"limit":64,"includeHidden":false}),
                    native,
                )
                .await
            {
                Ok(result) => {
                    self.models = result["data"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .take(64)
                        .map(catalog_model)
                        .collect();
                    self.models_at = Some(tokio::time::Instant::now());
                }
                Err(message) => {
                    error = Some(message);
                }
            }
        }
        Ok(
            json!({"models":self.models,"workspaces":self.workspaces,"error":error.or_else(||self.diagnostic.clone())}),
        )
    }

    pub(super) async fn change_workspace(
        &mut self,
        name: String,
        path: String,
        remove: bool,
    ) -> Result<Value, CodexError> {
        if name.len() > 128 || path.is_empty() || path.len() > 1024 {
            return Err(CodexError::Invalid(
                "Enter a directory path (up to 1024 bytes) and a name (up to 128 bytes)".into(),
            ));
        }
        let canonical = if remove {
            path
        } else {
            tokio::task::spawn_blocking(move || {
                let path = PathBuf::from(path)
                    .canonicalize()
                    .map_err(|error| CodexError::Invalid(error.to_string()))?;
                if !path.is_dir() {
                    return Err(CodexError::Invalid(
                        "Workspace must be an existing directory".into(),
                    ));
                }
                Ok(path.to_string_lossy().into_owned())
            })
            .await
            .map_err(|error| CodexError::Unavailable(error.to_string()))??
        };
        let mut workspaces = self.workspaces.clone();
        if remove {
            if self
                .workspaces
                .iter()
                .take(2)
                .any(|workspace| workspace.path == canonical)
            {
                return Err(CodexError::Conflict(
                    "Built-in workspaces cannot be removed".into(),
                ));
            }
            workspaces.retain(|workspace| workspace.path != canonical);
        } else if let Some(workspace) = self
            .workspaces
            .iter()
            .find(|workspace| workspace.path == canonical)
        {
            let id = workspace.id.clone();
            if let Some(workspace) = workspaces
                .iter_mut()
                .skip(2)
                .find(|workspace| workspace.id == id)
                && !name.trim().is_empty()
            {
                workspace.name = name.trim().into();
            }
        } else {
            if self.workspaces.len() >= 16 {
                return Err(CodexError::Overloaded);
            }
            workspaces.push(Workspace {
                id: canonical.clone(),
                name: if name.trim().is_empty() {
                    std::path::Path::new(&canonical)
                        .file_name()
                        .and_then(|name| name.to_str())
                        .unwrap_or("Workspace")
                        .into()
                } else {
                    name.trim().into()
                },
                path: canonical,
            });
        }
        let saved = serde_json::to_string(workspaces.get(2..).unwrap_or(&[]))
            .map_err(|error| CodexError::Storage(error.to_string()))?;
        self.store
            .run(move |store| store.save_setting("workspaces", &saved))
            .await
            .map_err(|error| CodexError::Storage(error.to_string()))?;
        self.workspaces = workspaces;
        Ok(json!({"workspaces":self.workspaces}))
    }

    pub(super) async fn notice(
        &mut self,
        id: &str,
        kind: &str,
        status: &str,
        native_id: &str,
    ) -> Result<(), String> {
        let Some(task) = self.tasks.get(id).cloned() else {
            return Ok(());
        };
        let notice = WebNotification {
            id: format!("{}:{id}:{kind}:{native_id}", self.epoch),
            task_id: id.into(),
            runtime_epoch: task.runtime_epoch.clone(),
            kind: kind.into(),
            status: status.into(),
            created_at_ms: crate::now_ms(),
            read_at_ms: None,
            route: None,
            result_title: None,
            summary: None,
            provider: None,
            workspace_name: None,
            terminal_id: None,
        };
        let answer = if matches!(kind, "completed" | "failed" | "interrupted") {
            self.answers
                .remove(id)
                .filter(|(turn, _, _)| kind == "completed" && turn == native_id)
        } else {
            None
        };
        let notice = self
            .store
            .run(move |store| {
                store.save_workbench_result(
                    &task,
                    &notice,
                    answer
                        .as_ref()
                        .map(|(_, text, trimmed)| (text.as_str(), *trimmed)),
                )
            })
            .await
            .map_err(|error| error.to_string())?;
        let frame = self.store.notification_frame(&notice);
        let _ = self.updates.send(Arc::new(Update {
            task_id: id.into(),
            summary: true,
            summary_frame: Some(frame.clone()),
            frame,
        }));
        Ok(())
    }
}
