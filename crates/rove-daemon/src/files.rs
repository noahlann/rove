use crate::{ApiError, AppState, identity::Principal, now_ms};
use axum::{
    Extension, Json,
    body::{Body, Bytes},
    extract::{Path, Query, State},
    http::{StatusCode, header},
    response::IntoResponse,
};
use rove_store::StoredFile;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::{File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    path::{Component, Path as FsPath, PathBuf},
    sync::Arc,
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio_util::io::ReaderStream;

pub(crate) const MAX_FILE: i64 = 10 * 1024 * 1024;

fn image_type(file: &mut File) -> Result<&'static str, ApiError> {
    let mut head = [0; 16];
    let size = file.read(&mut head).map_err(io)?;
    file.seek(SeekFrom::Start(0)).map_err(io)?;
    let head = &head[..size];
    if head.starts_with(b"\x89PNG\r\n\x1a\n") {
        Ok("image/png")
    } else if head.starts_with(b"\xff\xd8\xff") {
        Ok("image/jpeg")
    } else if head.starts_with(b"GIF87a") || head.starts_with(b"GIF89a") {
        Ok("image/gif")
    } else if head.starts_with(b"RIFF") && head.get(8..12) == Some(b"WEBP") {
        Ok("image/webp")
    } else {
        Err(invalid("Supported image formats: PNG, JPEG, GIF, WebP"))
    }
}

pub(crate) async fn validate_image(path: PathBuf) -> Result<(), ApiError> {
    blocking(move || {
        let mut file = storage_open(&path, false)?;
        if file.metadata().map_err(io)?.len() > MAX_FILE as u64 {
            return Err(invalid("Image exceeds 10 MiB"));
        }
        image_type(&mut file)?;
        Ok(())
    })
    .await
}

pub(crate) async fn native_image(
    store: &crate::StoreHandle,
    task: &str,
    encoded: &str,
) -> Result<String, ApiError> {
    if encoded.len() > 2 * 1024 * 1024 {
        return Err(invalid("Native inline image exceeds 1.5 MiB"));
    }
    let encoded = encoded.to_owned();
    let (data, digest) = blocking(move || {
        use base64::Engine;
        let data = base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .map_err(|_| invalid("Invalid native image encoding"))?;
        if data.len() > 1536 * 1024 {
            return Err(invalid("Native inline image exceeds 1.5 MiB"));
        }
        let digest = format!("{:x}", Sha256::digest(&data));
        Ok((data, digest))
    })
    .await?;
    let id = format!("{:x}", Sha256::digest(format!("{task}:{digest}")))[..32].to_owned();
    let key = id.clone();
    if let Ok(record) = store.run(move |store| store.file(&key)).await {
        if record.task_id == task && record.state == "ready" {
            return Ok(format!("artifact:{id}"));
        }
        return Err(invalid(
            "Native image is incomplete; historical replay can retry after maintenance",
        ));
    }
    let record = StoredFile {
        id: id.clone(),
        task_id: task.into(),
        owner: "native-output".into(),
        name: "native-image".into(),
        size: data.len() as i64,
        received: 0,
        state: "uploading".into(),
        sha256: None,
        created_at_ms: now_ms(),
        expires_at_ms: now_ms() + 3600000,
    };
    let saved = record.clone();
    store.run(move |store| store.reserve_file(&saved)).await?;
    let files = Files::new((*store.root).clone());
    let path = files.path(&id)?;
    let result = blocking(move || {
        prepare(&files.root)?;
        let mut file = storage_open(&path, true)?;
        file.write_all(&data).map_err(io)?;
        file.sync_all().map_err(io)?;
        file.seek(SeekFrom::Start(0)).map_err(io)?;
        image_type(&mut file)?;
        Ok(())
    })
    .await;
    if let Err(error) = result {
        let key = id.clone();
        let _ = store
            .run(move |store| store.cancel_file(&key, "native-output"))
            .await;
        return Err(error);
    }
    let key = id.clone();
    store
        .run(move |store| store.progress_file(&key, 0, record.size, Some(&digest)))
        .await?;
    Ok(format!("artifact:{id}"))
}

#[derive(Deserialize)]
pub(crate) struct MediaQuery {
    path: String,
}

pub(crate) async fn media(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<MediaQuery>,
) -> Result<impl IntoResponse, ApiError> {
    let permit = state
        .files
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| {
            failure(
                StatusCode::SERVICE_UNAVAILABLE,
                "file_busy",
                "At most four image downloads may run at once",
            )
        })?;
    if query.path.len() > 2048 {
        return Err(invalid("Image path is too long"));
    }
    let path = query.path.strip_prefix("sandbox:").unwrap_or(&query.path);
    let (workspace, declared) = crate::codex::routes::engine(&state)?
        .media_scope(id, path.to_owned())
        .await?;
    let source = FsPath::new(path);
    let relative = if source.is_absolute() {
        source
            .strip_prefix(&workspace)
            .ok()
            .and_then(|path| path.to_str())
    } else {
        Some(path)
    };
    let (root, relative) = if let Some(relative) = relative {
        (workspace, relative.to_owned())
    } else {
        if !declared {
            return Err(invalid("此图片不在工作区内，且当前会话没有对应的图片引用"));
        }
        ("/".into(), path.trim_start_matches('/').into())
    };
    let (file, mime, size) = blocking(move || {
        let mut file = workspace_file(&root, &relative, false)?;
        let size = file.metadata().map_err(io)?.len();
        if size > MAX_FILE as u64 {
            return Err(invalid("Image exceeds 10 MiB"));
        }
        let mime = image_type(&mut file)?;
        Ok((file, mime, size))
    })
    .await?;
    use futures_util::StreamExt;
    let stream = ReaderStream::with_capacity(
        tokio::io::AsyncReadExt::take(tokio::fs::File::from_std(file), size),
        65536,
    )
    .map(move |chunk| {
        let _ = &permit;
        chunk
    });
    Ok((
        [
            (header::CONTENT_TYPE, mime.to_owned()),
            (header::CONTENT_LENGTH, size.to_string()),
            (header::CACHE_CONTROL, "no-store".into()),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff".into()),
        ],
        Body::from_stream(stream),
    ))
}
#[derive(Clone)]
pub(crate) struct Files {
    pub root: Arc<PathBuf>,
    writes: Arc<Semaphore>,
    downloads: Arc<Semaphore>,
}
impl Files {
    pub fn new(root: PathBuf) -> Self {
        Self {
            root: Arc::new(root.join("artifacts")),
            writes: Arc::new(Semaphore::new(1)),
            downloads: Arc::new(Semaphore::new(4)),
        }
    }
    fn writer(&self) -> Result<OwnedSemaphorePermit, ApiError> {
        self.writes.clone().try_acquire_owned().map_err(|_| {
            failure(
                StatusCode::SERVICE_UNAVAILABLE,
                "file_busy",
                "A file operation is in progress; retry the same upload offset",
            )
        })
    }
    pub fn path(&self, id: &str) -> Result<PathBuf, ApiError> {
        if id.len() != 32 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(invalid("Invalid file identity"));
        }
        Ok(self.root.join(id))
    }
}
fn failure(status: StatusCode, code: &'static str, message: impl Into<String>) -> ApiError {
    ApiError::new(status, code, message)
}
fn invalid(message: impl Into<String>) -> ApiError {
    failure(StatusCode::BAD_REQUEST, "invalid_file", message)
}
fn io(error: std::io::Error) -> ApiError {
    failure(StatusCode::CONFLICT, "file_unavailable", error.to_string())
}
async fn blocking<T: Send + 'static>(
    operation: impl FnOnce() -> Result<T, ApiError> + Send + 'static,
) -> Result<T, ApiError> {
    tokio::task::spawn_blocking(operation)
        .await
        .map_err(|error| {
            failure(
                StatusCode::INTERNAL_SERVER_ERROR,
                "file_error",
                error.to_string(),
            )
        })?
}
fn owner(principal: &Principal) -> String {
    principal
        .id
        .clone()
        .unwrap_or_else(|| "administrator".into())
}
fn owned(file: &StoredFile, principal: &Principal) -> Result<(), ApiError> {
    if file.owner != owner(principal) {
        return Err(failure(
            StatusCode::FORBIDDEN,
            "file_owner",
            "Only the uploading device can modify this upload",
        ));
    }
    Ok(())
}
pub(crate) fn validate_relative(path: &str) -> Result<(), ApiError> {
    if path.len() > 1024
        || path.contains(['\\', '\0'])
        || FsPath::new(path).components().count() > 32
        || FsPath::new(path)
            .components()
            .any(|part| !matches!(part, Component::Normal(_)))
    {
        return Err(invalid(
            "Choose a relative workspace path without parent traversal",
        ));
    }
    Ok(())
}
#[cfg(unix)]
pub(crate) fn workspace_file(
    root: &str,
    relative: &str,
    directory: bool,
) -> Result<File, ApiError> {
    use std::os::fd::{AsRawFd, FromRawFd};
    validate_relative(relative)?;
    use std::os::unix::fs::OpenOptionsExt;
    let mut current = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY | libc::O_CLOEXEC)
        .open(root)
        .map_err(io)?;
    let parts = FsPath::new(relative).components().collect::<Vec<_>>();
    for (index, part) in parts.iter().enumerate() {
        use std::os::unix::ffi::OsStrExt;
        let name = std::ffi::CString::new(part.as_os_str().as_bytes())
            .map_err(|_| invalid("Invalid path component"))?;
        let flags = libc::O_RDONLY
            | libc::O_NOFOLLOW
            | libc::O_CLOEXEC
            | libc::O_NONBLOCK
            | if directory || index + 1 < parts.len() {
                libc::O_DIRECTORY
            } else {
                0
            };
        // The directory descriptor stays alive for openat; each returned descriptor is owned once.
        let fd = unsafe { libc::openat(current.as_raw_fd(), name.as_ptr(), flags) };
        if fd < 0 {
            return Err(io(std::io::Error::last_os_error()));
        }
        current = unsafe { File::from_raw_fd(fd) };
    }
    let metadata = current.metadata().map_err(io)?;
    if (directory && !metadata.is_dir()) || (!directory && !metadata.is_file()) {
        return Err(invalid("Only regular files and directories are available"));
    }
    Ok(current)
}
#[cfg(not(unix))]
pub(crate) fn workspace_file(_: &str, _: &str, _: bool) -> Result<File, ApiError> {
    Err(failure(
        StatusCode::NOT_IMPLEMENTED,
        "unsupported_platform",
        "Secure workspace file access requires Unix",
    ))
}
fn storage_open(path: &FsPath, create: bool) -> Result<File, ApiError> {
    let mut options = OpenOptions::new();
    options.read(true).write(create).create_new(create);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    options.open(path).map_err(io)
}
fn prepare(root: &FsPath) -> Result<(), ApiError> {
    std::fs::create_dir_all(root).map_err(io)?;
    if std::fs::symlink_metadata(root)
        .map_err(io)?
        .file_type()
        .is_symlink()
    {
        return Err(invalid("Artifact storage cannot be a symbolic link"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).map_err(io)?;
    }
    Ok(())
}
async fn task_root(state: &AppState, id: String) -> Result<String, ApiError> {
    Ok(crate::codex::routes::engine(state)?
        .subscribe(id)
        .await?
        .0
        .workspace
        .path)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct UploadInput {
    name: String,
    size: i64,
}
pub(crate) async fn start(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Path(task): Path<String>,
    Json(input): Json<UploadInput>,
) -> Result<Json<StoredFile>, ApiError> {
    if input.name.is_empty()
        || input.name.len() > 255
        || input
            .name
            .chars()
            .any(|c| c.is_control() || matches!(c, '/' | '\\'))
        || !(0..=MAX_FILE).contains(&input.size)
    {
        return Err(invalid(
            "Files need a plain name and may contain at most 10 MiB",
        ));
    }
    task_root(&state, task.clone()).await?;
    let _permit = state.files.writer()?;
    let file = StoredFile {
        id: crate::identity::secret(16)?,
        task_id: task,
        owner: owner(&principal),
        name: input.name,
        size: input.size,
        received: 0,
        state: "uploading".into(),
        sha256: None,
        created_at_ms: now_ms(),
        expires_at_ms: now_ms() + 3600000,
    };
    let saved = file.clone();
    state
        .store
        .run(move |store| store.reserve_file(&saved))
        .await?;
    let path = state.files.path(&file.id)?;
    let root = state.files.root.clone();
    if let Err(error) = blocking(move || {
        prepare(&root)?;
        storage_open(&path, true)?;
        Ok(())
    })
    .await
    {
        let id = file.id.clone();
        let owner = file.owner.clone();
        let _ = state
            .store
            .run(move |store| store.cancel_file(&id, &owner))
            .await;
        return Err(error);
    }
    Ok(Json(file))
}
#[derive(Deserialize)]
pub(crate) struct Offset {
    offset: i64,
}
pub(crate) async fn chunk(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Path(id): Path<String>,
    Query(input): Query<Offset>,
    bytes: Bytes,
) -> Result<Json<StoredFile>, ApiError> {
    if bytes.len() > 65536 || input.offset < 0 {
        return Err(invalid(
            "Upload chunks are at most 64 KiB with a nonnegative offset",
        ));
    }
    let _permit = state.files.writer()?;
    let key = id.clone();
    let file = state.store.run(move |store| store.file(&key)).await?;
    owned(&file, &principal)?;
    if file.state != "uploading" && file.state != "ready" {
        return Err(failure(
            StatusCode::GONE,
            "upload_expired",
            "This upload is no longer active",
        ));
    }
    if file.state == "uploading" && file.expires_at_ms <= now_ms() {
        return Err(failure(
            StatusCode::GONE,
            "upload_expired",
            "This upload has expired",
        ));
    }
    let end = input
        .offset
        .checked_add(bytes.len() as i64)
        .ok_or_else(|| invalid("Invalid chunk offset"))?;
    if end > file.size || input.offset > file.received {
        return Err(failure(
            StatusCode::CONFLICT,
            "upload_offset",
            format!("Continue from byte {}", file.received),
        ));
    }
    let path = state.files.path(&id)?;
    let saved = file.clone();
    let digest = blocking(move || {
        let mut options = OpenOptions::new();
        options.read(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.custom_flags(libc::O_NOFOLLOW);
        }
        let mut output = options.open(path).map_err(io)?;
        if input.offset < saved.received || saved.state == "ready" {
            if end > saved.received {
                return Err(invalid("Retry the complete original chunk"));
            }
            output
                .seek(SeekFrom::Start(input.offset as u64))
                .map_err(io)?;
            let mut existing = vec![0; bytes.len()];
            output.read_exact(&mut existing).map_err(io)?;
            if existing.as_slice() != bytes.as_ref() {
                return Err(failure(
                    StatusCode::CONFLICT,
                    "upload_conflict",
                    "This offset already contains different bytes",
                ));
            }
            return Ok(saved.sha256);
        }
        output.set_len(saved.received as u64).map_err(io)?;
        output
            .seek(SeekFrom::Start(input.offset as u64))
            .map_err(io)?;
        output.write_all(&bytes).map_err(io)?;
        output.sync_data().map_err(io)?;
        if end == saved.size {
            output.seek(SeekFrom::Start(0)).map_err(io)?;
            let mut hash = Sha256::new();
            let mut buffer = [0; 65536];
            loop {
                let count = output.read(&mut buffer).map_err(io)?;
                if count == 0 {
                    break;
                }
                hash.update(&buffer[..count]);
            }
            Ok(Some(format!("{:x}", hash.finalize())))
        } else {
            Ok(None)
        }
    })
    .await?;
    if input.offset < file.received || file.state == "ready" {
        return Ok(Json(file));
    }
    Ok(Json(
        state
            .store
            .run(move |store| store.progress_file(&id, input.offset, end, digest.as_deref()))
            .await?,
    ))
}
pub(crate) async fn remove_artifact(path: PathBuf) -> std::io::Result<()> {
    let wav = path.with_extension("wav");
    // Remove the source first so a racing native handoff cannot recreate the link.
    for name in [path, wav] {
        match tokio::fs::remove_file(name).await {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

pub(crate) async fn cancel(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let _permit = state.files.writer()?;
    let path = state.files.path(&id)?;
    let owner = owner(&principal);
    state
        .store
        .run(move |store| store.cancel_file(&id, &owner))
        .await?;
    remove_artifact(path).await.map_err(io)?;
    Ok(Json(json!({"status":"cancelled"})))
}
pub(crate) async fn list(
    State(state): State<AppState>,
    Path(task): Path<String>,
) -> Result<Json<Value>, ApiError> {
    Ok(Json(
        json!({"items":state.store.run(move|store|store.files(&task)).await?}),
    ))
}
pub(crate) async fn status(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<StoredFile>, ApiError> {
    Ok(Json(state.store.run(move |store| store.file(&id)).await?))
}
pub(crate) async fn content(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let permit = state
        .files
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| {
            failure(
                StatusCode::SERVICE_UNAVAILABLE,
                "file_busy",
                "At most four downloads may run at once",
            )
        })?;
    let key = id.clone();
    let record = state.store.run(move |store| store.file(&key)).await?;
    if record.state != "ready" {
        return Err(failure(
            StatusCode::CONFLICT,
            "file_incomplete",
            "The file is not ready",
        ));
    }
    let path = state.files.path(&id)?;
    let file = blocking(move || storage_open(&path, false)).await?;
    if file.metadata().map_err(io)?.len() != record.size as u64 {
        return Err(failure(
            StatusCode::CONFLICT,
            "file_changed",
            "Stored file size changed",
        ));
    }
    use futures_util::StreamExt;
    let stream =
        ReaderStream::with_capacity(tokio::fs::File::from_std(file), 65536).map(move |chunk| {
            let _ = &permit;
            chunk
        });
    let encoded = record
        .name
        .bytes()
        .map(|b| format!("%{b:02X}"))
        .collect::<String>();
    Ok((
        [
            (header::CONTENT_TYPE, "application/octet-stream".to_owned()),
            (header::CONTENT_LENGTH, record.size.to_string()),
            (
                header::CONTENT_DISPOSITION,
                format!(
                    "attachment; filename=\"{}\"; filename*=UTF-8''{encoded}",
                    record.id
                ),
            ),
            (header::CACHE_CONTROL, "no-store".to_owned()),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff".to_owned()),
        ],
        Body::from_stream(stream),
    ))
}
#[derive(Deserialize)]
pub(crate) struct Location {
    #[serde(default)]
    path: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct DirectoryQuery {
    workspace_id: Option<String>,
    #[serde(default)]
    path: String,
}

pub(crate) async fn directories(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Query(query): Query<DirectoryQuery>,
) -> Result<Json<Value>, ApiError> {
    if !principal.control() {
        return Err(failure(StatusCode::FORBIDDEN, "read_only", "需要控制权限"));
    }
    let permit = state
        .files
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| {
            failure(
                StatusCode::SERVICE_UNAVAILABLE,
                "file_busy",
                "电脑正忙，请稍后重试",
            )
        })?;
    let root = match query.workspace_id {
        Some(id) => {
            crate::codex::routes::engine(&state)?
                .roots()
                .await?
                .into_iter()
                .find(|w| w.id == id)
                .ok_or_else(|| invalid("工作区已变化，请刷新"))?
                .path
        }
        None => "/".to_owned(),
    };
    blocking(move || {
        let _permit = permit;
        directory_listing(&root, &query.path, true).map(Json)
    })
    .await
}

fn directory_listing(
    root: &str,
    relative: &str,
    directories_only: bool,
) -> Result<Value, ApiError> {
    let directory = workspace_file(root, relative, true)?;
    #[cfg(unix)]
    let path = {
        use std::os::fd::AsRawFd;
        format!("/proc/self/fd/{}", directory.as_raw_fd())
    };
    #[cfg(not(unix))]
    let path = String::new();
    let mut entries = Vec::new();
    let mut trimmed = false;
    for (index, entry) in std::fs::read_dir(path).map_err(io)?.take(513).enumerate() {
        if index == 512 {
            trimmed = true;
            break;
        }
        let entry = entry.map_err(io)?;
        let kind = entry.file_type().map_err(io)?;
        if directories_only {
            if kind.is_dir()
                && let Ok(name) = entry.file_name().into_string()
                && !name.contains('\\')
            {
                entries.push(json!({"name": name}));
            }
        } else if kind.is_file() || kind.is_dir() {
            let size = entry.metadata().map_err(io)?.len();
            entries.push(json!({"name": entry.file_name().to_string_lossy(), "directory": kind.is_dir(), "size": size}));
        }
    }
    entries.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
    Ok(json!({"path": relative, "items": entries, "truncated": trimmed}))
}

pub(crate) async fn browse(
    State(state): State<AppState>,
    Path(task): Path<String>,
    Query(input): Query<Location>,
) -> Result<Json<Value>, ApiError> {
    let root = task_root(&state, task).await?;
    let value = blocking(move || directory_listing(&root, &input.path, false)).await?;
    Ok(Json(value))
}
const PREVIEW_LIMIT: usize = 64 * 1024;

fn workspace_relative<'a>(root: &str, path: &'a str) -> Result<&'a str, ApiError> {
    let source = FsPath::new(path);
    let relative = if source.is_absolute() {
        source
            .strip_prefix(root)
            .ok()
            .and_then(FsPath::to_str)
            .ok_or_else(|| invalid("文件不在当前工作区"))?
    } else {
        path
    };
    validate_relative(relative)?;
    Ok(relative)
}

fn text_preview(root: &str, path: &str) -> Result<Value, ApiError> {
    let path = workspace_relative(root, path)?;
    let file = workspace_file(root, path, false)?;
    let mut bytes = Vec::with_capacity(PREVIEW_LIMIT + 1);
    file.take((PREVIEW_LIMIT + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(io)?;
    let truncated = bytes.len() > PREVIEW_LIMIT;
    bytes.truncate(PREVIEW_LIMIT);
    if bytes.contains(&0) {
        return Err(invalid("二进制文件暂不支持文本预览"));
    }
    let text = match std::str::from_utf8(&bytes) {
        Ok(text) => text,
        Err(error) if truncated && error.error_len().is_none() => {
            std::str::from_utf8(&bytes[..error.valid_up_to()]).map_err(|_| invalid("无效 UTF-8"))?
        }
        Err(_) => return Err(invalid("仅支持 UTF-8 文本预览")),
    };
    Ok(json!({"text":text,"truncated":truncated}))
}

pub(crate) async fn preview(
    State(state): State<AppState>,
    Path(task): Path<String>,
    Query(input): Query<Location>,
) -> Result<impl IntoResponse, ApiError> {
    let permit = state
        .files
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| {
            failure(
                StatusCode::SERVICE_UNAVAILABLE,
                "file_busy",
                "文件预览繁忙，请重试",
            )
        })?;
    let root = task_root(&state, task).await?;
    let value = blocking(move || {
        let _permit = permit;
        text_preview(&root, &input.path)
    })
    .await?;
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(value)))
}

pub(crate) async fn export(
    State(state): State<AppState>,
    Extension(principal): Extension<Principal>,
    Path(task): Path<String>,
    Json(input): Json<Location>,
) -> Result<Json<StoredFile>, ApiError> {
    let root = task_root(&state, task.clone()).await?;
    let relative = workspace_relative(&root, &input.path)?.to_owned();
    let _permit = state.files.writer()?;
    let name = FsPath::new(&input.path)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("export")
        .to_owned();
    let source = blocking(move || workspace_file(&root, &relative, false)).await?;
    let metadata = source.metadata().map_err(io)?;
    if metadata.len() > MAX_FILE as u64 {
        return Err(invalid("Exports are limited to 10 MiB"));
    }
    let file = StoredFile {
        id: crate::identity::secret(16)?,
        task_id: task,
        owner: owner(&principal),
        name: "export".into(),
        size: metadata.len() as i64,
        received: 0,
        state: "uploading".into(),
        sha256: None,
        created_at_ms: now_ms(),
        expires_at_ms: now_ms() + 3600000,
    };
    let mut record = file;
    record.name = name;
    let saved = record.clone();
    state
        .store
        .run(move |store| store.reserve_file(&saved))
        .await?;
    let path = state.files.path(&record.id)?;
    let storage = state.files.root.clone();
    let result = blocking(move || {
        prepare(&storage)?;
        let mut output = storage_open(&path, true)?;
        let mut source = source;
        let mut hash = Sha256::new();
        let mut buffer = [0; 65536];
        let mut count = 0u64;
        loop {
            let n = source.read(&mut buffer).map_err(io)?;
            if n == 0 {
                break;
            }
            count += n as u64;
            if count > metadata.len() {
                return Err(failure(
                    StatusCode::CONFLICT,
                    "file_changed",
                    "File changed during export",
                ));
            }
            output.write_all(&buffer[..n]).map_err(io)?;
            hash.update(&buffer[..n]);
        }
        let after = source.metadata().map_err(io)?;
        if count != metadata.len() || after.modified().ok() != metadata.modified().ok() {
            return Err(failure(
                StatusCode::CONFLICT,
                "file_changed",
                "File changed during export",
            ));
        }
        output.sync_all().map_err(io)?;
        Ok(format!("{:x}", hash.finalize()))
    })
    .await;
    match result {
        Ok(digest) => {
            let id = record.id;
            let size = record.size;
            Ok(Json(
                state
                    .store
                    .run(move |store| store.progress_file(&id, 0, size, Some(&digest)))
                    .await?,
            ))
        }
        Err(error) => {
            let id = record.id;
            let owner = record.owner;
            let _ = state
                .store
                .run(move |store| store.cancel_file(&id, &owner))
                .await;
            Err(error)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn native_inline_images_are_deduplicated_scoped_and_reject_active_formats() {
        let directory = tempfile::tempdir().unwrap();
        let store = crate::StoreHandle::open(directory.path().join("images.db"), false)
            .await
            .unwrap();
        let image = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=";
        let first = native_image(&store, "thread-a", image).await.unwrap();
        assert_eq!(
            native_image(&store, "thread-a", image).await.unwrap(),
            first
        );
        assert_ne!(
            native_image(&store, "thread-b", image).await.unwrap(),
            first
        );
        let key = first.strip_prefix("artifact:").unwrap().to_owned();
        let record = store.run(move |store| store.file(&key)).await.unwrap();
        assert_eq!(record.state, "ready");
        assert_eq!(record.task_id, "thread-a");
        assert!(record.sha256.is_some());
        validate_image(
            Files::new(directory.path().to_path_buf())
                .path(&record.id)
                .unwrap(),
        )
        .await
        .unwrap();
        use base64::Engine;
        let svg = base64::engine::general_purpose::STANDARD
            .encode(b"<svg xmlns='http://www.w3.org/2000/svg'><script>alert(1)</script></svg>");
        assert!(native_image(&store, "thread-a", &svg).await.is_err());
        assert!(native_image(&store, "thread-a", "invalid!").await.is_err());
        store.drain().await.unwrap();
    }
    use crate::StoreHandle;
    use axum::{Router, http::Request};
    use http_body_util::BodyExt;
    use tower::ServiceExt;

    async fn fixture() -> (tempfile::TempDir, Router, StoreHandle, String) {
        let directory = tempfile::tempdir().unwrap();
        let store = StoreHandle::open(directory.path().join("test.db"), false)
            .await
            .unwrap();
        let id = "0123456789abcdef0123456789abcdef".to_owned();
        let key = id.clone();
        store
            .run(move |store| {
                store.reserve_file(&StoredFile {
                    id: key,
                    task_id: "test-task".into(),
                    owner: "administrator".into(),
                    name: "report.txt".into(),
                    size: 4,
                    received: 0,
                    state: "uploading".into(),
                    sha256: None,
                    created_at_ms: now_ms(),
                    expires_at_ms: now_ms() + 3600000,
                })
            })
            .await
            .unwrap();
        std::fs::create_dir(directory.path().join("artifacts")).unwrap();
        File::create(directory.path().join("artifacts").join(&id)).unwrap();
        let router = crate::app(store.clone(), "test-token-1234567890").unwrap();
        (directory, router, store, id)
    }
    async fn call(router: &Router, path: &str, method: &str, body: &[u8]) -> (StatusCode, Vec<u8>) {
        let response = router
            .clone()
            .oneshot(
                Request::builder()
                    .uri(path)
                    .method(method)
                    .header("authorization", "Bearer test-token-1234567890")
                    .body(Body::from(body.to_vec()))
                    .unwrap(),
            )
            .await
            .unwrap();
        let status = response.status();
        (
            status,
            response
                .into_body()
                .collect()
                .await
                .unwrap()
                .to_bytes()
                .to_vec(),
        )
    }
    #[tokio::test]
    async fn resumable_chunks_deduplicate_check_bytes_and_stream_an_immutable_file() {
        let (_directory, router, store, id) = fixture().await;
        assert_eq!(
            call(
                &router,
                &format!("/v1/files/{id}/chunks?offset=0"),
                "PUT",
                b"ab"
            )
            .await
            .0,
            StatusCode::OK
        );
        assert_eq!(
            call(
                &router,
                &format!("/v1/files/{id}/chunks?offset=0"),
                "PUT",
                b"ab"
            )
            .await
            .0,
            StatusCode::OK
        );
        assert_eq!(
            call(
                &router,
                &format!("/v1/files/{id}/chunks?offset=0"),
                "PUT",
                b"xy"
            )
            .await
            .0,
            StatusCode::CONFLICT
        );
        assert_eq!(
            call(
                &router,
                &format!("/v1/files/{id}/chunks?offset=3"),
                "PUT",
                b"z"
            )
            .await
            .0,
            StatusCode::CONFLICT
        );
        assert_eq!(
            call(&router, &format!("/v1/files/{id}/content"), "GET", b"")
                .await
                .0,
            StatusCode::CONFLICT
        );
        let (status, body) = call(
            &router,
            &format!("/v1/files/{id}/chunks?offset=2"),
            "PUT",
            b"cd",
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let file: StoredFile = serde_json::from_slice(&body).unwrap();
        assert_eq!(file.state, "ready");
        assert_eq!(file.sha256.unwrap(), crate::identity::hash("abcd"));
        assert_eq!(
            call(&router, &format!("/v1/files/{id}/content"), "GET", b"").await,
            (StatusCode::OK, b"abcd".to_vec())
        );
        let key = id.clone();
        store
            .run(move |store| {
                store.accept_managed_command(
                    "epoch",
                    &json!({"command":{"attachments":[key]}}).to_string(),
                    &rove_core::workbench::WorkReceipt {
                        command_id: "send".into(),
                        task_id: Some("test-task".into()),
                        status: "dispatching".into(),
                        message: None,
                    },
                    now_ms(),
                )
            })
            .await
            .unwrap();
        assert_eq!(
            call(&router, &format!("/v1/files/{id}/cancel"), "POST", b"")
                .await
                .0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(&router, &format!("/v1/files/{id}/content"), "GET", b"")
                .await
                .0,
            StatusCode::OK
        );
    }
    #[tokio::test]
    async fn chunk_limits_and_cancelled_uploads_are_enforced() {
        let (_directory, router, _store, id) = fixture().await;
        assert_eq!(
            call(
                &router,
                &format!("/v1/files/{id}/chunks?offset=0"),
                "PUT",
                &vec![0; 65537]
            )
            .await
            .0,
            StatusCode::PAYLOAD_TOO_LARGE
        );
        assert_eq!(
            call(&router, &format!("/v1/files/{id}/cancel"), "POST", b"")
                .await
                .0,
            StatusCode::OK
        );
        assert_eq!(
            call(
                &router,
                &format!("/v1/files/{id}/chunks?offset=0"),
                "PUT",
                b"ab"
            )
            .await
            .0,
            StatusCode::GONE
        );
    }
    #[cfg(unix)]
    #[test]
    fn preview_bounds_utf8_and_rejects_binary_and_traversal() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_str().unwrap();
        let prefix = "a".repeat(PREVIEW_LIMIT - 1);
        std::fs::write(dir.path().join("text"), format!("{prefix}中文")).unwrap();
        let result = text_preview(root, "text").unwrap();
        assert_eq!(result["text"], prefix);
        assert_eq!(result["truncated"], true);
        std::fs::write(dir.path().join("bin"), b"ab\0cd").unwrap();
        assert!(text_preview(root, "bin").is_err());
        assert!(text_preview(root, "../outside").is_err());
        assert!(text_preview(root, &format!("{root}/text")).is_ok());
        assert!(workspace_relative(root, &format!("{root}-other/text")).is_err());
        assert!(workspace_relative(root, &format!("{root}/../outside")).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn workspace_access_rejects_parent_paths_and_symlinks_at_every_component() {
        use std::os::unix::fs::symlink;
        let directory = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::fs::write(outside.path().join("secret"), b"outside").unwrap();
        symlink(outside.path(), directory.path().join("escape")).unwrap();
        symlink(outside.path().join("secret"), directory.path().join("link")).unwrap();
        let root = directory.path().to_str().unwrap();
        let linked_root = directory.path().join("linked-root");
        symlink(outside.path(), &linked_root).unwrap();
        assert!(workspace_file(linked_root.to_str().unwrap(), "secret", false).is_err());
        assert!(workspace_file(root, "escape/secret", false).is_err());
        assert!(workspace_file(root, "link", false).is_err());
        assert!(workspace_file(root, "../secret", false).is_err());
        assert!(workspace_file(root, "/etc/passwd", false).is_err());
        std::fs::write(directory.path().join("good"), b"inside").unwrap();
        std::fs::create_dir(directory.path().join("project")).unwrap();
        let page = directory_listing(root, "", true).unwrap();
        assert_eq!(page["items"], json!([{"name":"project"}]));
        assert!(directory_listing(root, "escape", true).is_err());
        assert!(directory_listing(root, "project/..", true).is_err());
        assert_eq!(
            workspace_file(root, "good", false)
                .unwrap()
                .metadata()
                .unwrap()
                .len(),
            6
        );
    }
}
