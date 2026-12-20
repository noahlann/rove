use super::{CodexError, CodexHandle, WorkCommand};
use crate::{ApiError, AppState};
use axum::{
    Json,
    extract::{Path, Query, State, rejection::JsonRejection},
    http::StatusCode,
};
use rove_core::workbench::{TaskView, WorkReceipt};
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
pub(crate) struct HistoryQuery {
    cursor: Option<String>,
    search: Option<String>,
    #[serde(default)]
    archived: bool,
}

pub(crate) async fn history(
    State(state): State<AppState>,
    Query(query): Query<HistoryQuery>,
) -> Result<Json<Value>, ApiError> {
    Ok(Json(
        engine(&state)?
            .history(query.cursor, query.search, query.archived)
            .await?,
    ))
}

pub(crate) async fn catalog(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    Ok(Json(engine(&state)?.catalog().await?))
}
pub(crate) async fn attention(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    Ok(Json(
        engine(&state)?.overview().await?.0["attention"].clone(),
    ))
}
pub(crate) async fn receipt(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<WorkReceipt>, ApiError> {
    Ok(Json(engine(&state)?.receipt(id).await?))
}
pub(crate) async fn manage(
    State(state): State<AppState>,
    Path((id, operation)): Path<(String, String)>,
    payload: Result<Json<WorkCommand>, JsonRejection>,
) -> Result<(StatusCode, Json<WorkReceipt>), ApiError> {
    if !matches!(
        operation.as_str(),
        "rename"
            | "archive"
            | "delete"
            | "unarchive"
            | "fork"
            | "revert"
            | "goal-set"
            | "goal-clear"
            | "settings"
            | "compact"
            | "review"
    ) {
        return Err(CodexError::Invalid("Unknown session operation".into()).into());
    }
    Ok((
        StatusCode::ACCEPTED,
        Json(
            engine(&state)?
                .execute(Some(id), None, &operation, command(payload)?)
                .await?,
        ),
    ))
}
pub(crate) async fn turns(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<HistoryQuery>,
) -> Result<Json<Value>, ApiError> {
    Ok(Json(engine(&state)?.turns(id, query.cursor).await?))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct WorkspaceInput {
    name: String,
    path: String,
    #[serde(default)]
    remove: bool,
}
pub(crate) async fn workspace(
    State(state): State<AppState>,
    axum::Extension(principal): axum::Extension<crate::identity::Principal>,
    Json(input): Json<WorkspaceInput>,
) -> Result<Json<Value>, ApiError> {
    crate::identity::admin(&principal)?;
    Ok(Json(
        engine(&state)?
            .workspace(input.name, input.path, input.remove)
            .await?,
    ))
}
pub(crate) async fn history_items(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<HistoryQuery>,
) -> Result<Json<Value>, ApiError> {
    Ok(Json(
        engine(&state)?
            .page(
                id,
                query.cursor.ok_or_else(|| {
                    ApiError::new(
                        StatusCode::BAD_REQUEST,
                        "invalid_input",
                        "History cursor required",
                    )
                })?,
            )
            .await?,
    ))
}

pub(crate) async fn resume(
    State(state): State<AppState>,
    Path(id): Path<String>,
    payload: Result<Json<WorkCommand>, JsonRejection>,
) -> Result<(StatusCode, Json<WorkReceipt>), ApiError> {
    Ok((
        StatusCode::ACCEPTED,
        Json(
            engine(&state)?
                .execute(Some(id), None, "resume", command(payload)?)
                .await?,
        ),
    ))
}

impl From<CodexError> for ApiError {
    fn from(error: CodexError) -> Self {
        let (status, code) = match &error {
            CodexError::Invalid(_) => (StatusCode::BAD_REQUEST, "invalid_input"),
            CodexError::Conflict(_) => (StatusCode::CONFLICT, "command_conflict"),
            CodexError::Unavailable(_) => (StatusCode::SERVICE_UNAVAILABLE, "codex_unavailable"),
            CodexError::Storage(_) => (StatusCode::INTERNAL_SERVER_ERROR, "store_error"),
            CodexError::NotFound => (StatusCode::NOT_FOUND, "task_not_found"),
            CodexError::Overloaded => (StatusCode::SERVICE_UNAVAILABLE, "overloaded"),
        };
        ApiError::new(status, code, error.to_string())
    }
}

pub(crate) fn engine(state: &AppState) -> Result<&CodexHandle, ApiError> {
    state.codex.as_ref().ok_or_else(|| {
        ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "codex_unavailable",
            "真实 Codex 尚未启用，请用 --codex 启动服务",
        )
    })
}

fn command(payload: Result<Json<WorkCommand>, JsonRejection>) -> Result<WorkCommand, ApiError> {
    payload.map(|Json(command)| command).map_err(|error| {
        ApiError::new(
            error.status(),
            if error.status() == StatusCode::PAYLOAD_TOO_LARGE {
                "payload_too_large"
            } else {
                "invalid_input"
            },
            "请检查输入，单次提交上限16 KiB",
        )
    })
}

pub(crate) async fn list(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let mut result = engine(&state)?.list().await?;
    result["capabilities"]["native_slash"] =
        Value::Bool(result["mode"] == "shared_codex" && crate::terminal::codex_tui_installed());
    Ok(Json(result))
}
pub(crate) async fn task(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<TaskView>, ApiError> {
    Ok(Json(engine(&state)?.subscribe(id).await?.0))
}
pub(crate) async fn create(
    State(state): State<AppState>,
    payload: Result<Json<WorkCommand>, JsonRejection>,
) -> Result<(StatusCode, Json<WorkReceipt>), ApiError> {
    Ok((
        StatusCode::ACCEPTED,
        Json(
            engine(&state)?
                .execute(None, None, "create", command(payload)?)
                .await?,
        ),
    ))
}
pub(crate) async fn message(
    State(state): State<AppState>,
    Path(id): Path<String>,
    payload: Result<Json<WorkCommand>, JsonRejection>,
) -> Result<(StatusCode, Json<WorkReceipt>), ApiError> {
    Ok((
        StatusCode::ACCEPTED,
        Json(
            engine(&state)?
                .execute(Some(id), None, "message", command(payload)?)
                .await?,
        ),
    ))
}
pub(crate) async fn interrupt(
    State(state): State<AppState>,
    Path(id): Path<String>,
    payload: Result<Json<WorkCommand>, JsonRejection>,
) -> Result<(StatusCode, Json<WorkReceipt>), ApiError> {
    Ok((
        StatusCode::ACCEPTED,
        Json(
            engine(&state)?
                .execute(Some(id), None, "interrupt", command(payload)?)
                .await?,
        ),
    ))
}
pub(crate) async fn decide(
    State(state): State<AppState>,
    Path((id, request)): Path<(String, String)>,
    payload: Result<Json<WorkCommand>, JsonRejection>,
) -> Result<(StatusCode, Json<WorkReceipt>), ApiError> {
    Ok((
        StatusCode::ACCEPTED,
        Json(
            engine(&state)?
                .execute(Some(id), Some(request), "decision", command(payload)?)
                .await?,
        ),
    ))
}
