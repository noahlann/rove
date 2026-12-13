use axum::{
    Router,
    body::Body,
    extract::Path,
    http::StatusCode,
    http::{HeaderValue, header},
    response::{IntoResponse, Redirect, Response},
    routing::get,
};
use std::path::{Component, PathBuf};
use tokio_util::io::ReaderStream;

async fn client_asset(root: Option<PathBuf>, path: String) -> Response {
    let Some(root) = root else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            "Flutter client is not installed",
        )
            .into_response();
    };
    if path.len() > 1024 || path.contains('\\') || std::path::Path::new(&path).components().any(|part| !matches!(part, Component::Normal(value) if !value.to_string_lossy().starts_with('.'))) {
        return StatusCode::NOT_FOUND.into_response();
    }
    let file_path = root.join(if path.is_empty() { "index.html" } else { &path });
    let Ok(canonical) = tokio::fs::canonicalize(&file_path).await else {
        return StatusCode::NOT_FOUND.into_response();
    };
    if !canonical.starts_with(&root) {
        return StatusCode::NOT_FOUND.into_response();
    }
    let Ok(file) = tokio::fs::File::open(canonical).await else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let Ok(metadata) = file.metadata().await else {
        return StatusCode::NOT_FOUND.into_response();
    };
    if !metadata.is_file() || metadata.len() > 32 * 1024 * 1024 {
        return StatusCode::NOT_FOUND.into_response();
    }
    let mime = match file_path
        .extension()
        .and_then(|value| value.to_str())
        .unwrap_or("")
    {
        "html" => "text/html; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "wasm" => "application/wasm",
        "json" | "map" => "application/json",
        "css" => "text/css",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        "woff2" => "font/woff2",
        "woff" => "font/woff",
        "png" => "image/png",
        "ico" => "image/x-icon",
        "svg" => "image/svg+xml",
        "bin" | "frag" | "" => "application/octet-stream",
        _ => return StatusCode::NOT_FOUND.into_response(),
    };
    (
        [
            (header::CONTENT_TYPE, mime.to_owned()),
            (header::CONTENT_LENGTH, metadata.len().to_string()),
            (header::CACHE_CONTROL, "no-store".to_owned()),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff".to_owned()),
            (header::CONTENT_SECURITY_POLICY, "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' blob: data:; font-src 'self' data:; connect-src 'self'; worker-src 'self' blob:; base-uri 'self'; frame-ancestors 'none'; form-action 'none'".to_owned()),
        ],
        Body::from_stream(ReaderStream::with_capacity(file, 64 * 1024)),
    ).into_response()
}

fn asset(content_type: &'static str, body: &'static str) -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, HeaderValue::from_static(content_type)),
            (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
            (
                header::CONTENT_SECURITY_POLICY,
                HeaderValue::from_static(
                    "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' blob:; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'",
                ),
            ),
            (
                header::X_CONTENT_TYPE_OPTIONS,
                HeaderValue::from_static("nosniff"),
            ),
        ],
        body,
    )
}

pub(crate) fn routes() -> Router {
    let client_root = std::env::var_os("ROVE_CLIENT_DIR")
        .map(PathBuf::from)
        .or_else(|| {
            std::env::current_exe()
                .ok()?
                .parent()
                .map(|parent| parent.join("client"))
        })
        .and_then(|path| path.canonicalize().ok());
    let index_root = client_root.clone();
    Router::new()
        .route("/client", get(|| async { Redirect::temporary("/client/") }))
        .route(
            "/client/",
            get(move || client_asset(index_root.clone(), String::new())),
        )
        .route(
            "/client/{*path}",
            get(move |Path(path): Path<String>| client_asset(client_root.clone(), path)),
        )
        .route(
            "/conversation.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/conversation.js"),
                )
            }),
        )
        .route(
            "/vendor/marked.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/vendor/marked/lib/marked.umd.js"),
                )
            }),
        )
        .route(
            "/vendor/purify.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/vendor/dompurify/dist/purify.min.js"),
                )
            }),
        )
        .route(
            "/vendor/highlight.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/vendor/highlight/highlight.min.js"),
                )
            }),
        )
        .route(
            "/operations.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/operations.js"),
                )
            }),
        )
        .route(
            "/terminal.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/terminal.js"),
                )
            }),
        )
        .route(
            "/vendor/xterm.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/vendor/xterm/lib/xterm.js"),
                )
            }),
        )
        .route(
            "/vendor/xterm.css",
            get(|| async {
                asset(
                    "text/css; charset=utf-8",
                    include_str!("../../../apps/web/vendor/xterm/css/xterm.css"),
                )
            }),
        )
        .route(
            "/",
            get(|| async {
                asset(
                    "text/html; charset=utf-8",
                    include_str!("../../../apps/web/index.html"),
                )
            }),
        )
        .route(
            "/debug/",
            get(|| async {
                asset(
                    "text/html; charset=utf-8",
                    include_str!("../../../apps/web/index.html"),
                )
            }),
        )
        .route(
            "/app.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/app.js"),
                )
            }),
        )
        .route(
            "/management.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/management.js"),
                )
            }),
        )
        .route(
            "/files.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/web/files.js"),
                )
            }),
        )
        .route(
            "/style.css",
            get(|| async {
                asset(
                    "text/css; charset=utf-8",
                    include_str!("../../../apps/web/style.css"),
                )
            }),
        )
        .route(
            "/rove-mark.svg",
            get(|| async {
                asset(
                    "image/svg+xml",
                    include_str!("../../../design/assets/rove-mark.svg"),
                )
            }),
        )
        .route(
            "/debug/raw/",
            get(|| async {
                asset(
                    "text/html; charset=utf-8",
                    include_str!("../../../apps/server-test/index.html"),
                )
            }),
        )
        .route(
            "/debug/app.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_str!("../../../apps/server-test/app.js"),
                )
            }),
        )
        .route(
            "/debug/style.css",
            get(|| async {
                asset(
                    "text/css; charset=utf-8",
                    include_str!("../../../apps/server-test/style.css"),
                )
            }),
        )
}

#[cfg(test)]
mod tests {
    use super::*;
    use http_body_util::BodyExt;
    #[tokio::test]
    async fn compiled_client_assets_are_bounded_and_confined_to_release_root() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        std::fs::write(root.join("rove_core.wasm"), b"wasm").unwrap();
        let response = client_asset(Some(root.clone()), "rove_core.wasm".into()).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "application/wasm");
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            "wasm"
        );
        for path in [
            "../Cargo.toml",
            "/etc/passwd",
            ".secret",
            "nested/../../secret",
            "bad\\file",
        ] {
            assert_eq!(
                client_asset(Some(root.clone()), path.into()).await.status(),
                StatusCode::NOT_FOUND
            );
        }
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink("/etc/passwd", root.join("outside.js")).unwrap();
            assert_eq!(
                client_asset(Some(root.clone()), "outside.js".into())
                    .await
                    .status(),
                StatusCode::NOT_FOUND
            );
        }
        let file = std::fs::File::create(root.join("large.wasm")).unwrap();
        file.set_len(33 * 1024 * 1024).unwrap();
        assert_eq!(
            client_asset(Some(root), "large.wasm".into()).await.status(),
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            client_asset(None, String::new()).await.status(),
            StatusCode::SERVICE_UNAVAILABLE
        );
    }
}
