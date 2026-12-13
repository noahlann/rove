use anyhow::{Context, Result};
use rove_daemon::{CodexHandle, StoreHandle, app_with_codex};
use std::{net::SocketAddr, path::PathBuf};

#[tokio::main(worker_threads = 2)]
async fn main() -> Result<()> {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    if arguments.iter().any(|argument| argument == "--help") {
        println!(
            "Rove daemon\n\nROVE_TOKEN=TOKEN cargo run -p rove-daemon -- [--codex] [--demo]\n\nROVE_LISTEN defaults to 127.0.0.1:4783. ROVE_DATABASE defaults to .rove/rove.db.\n--codex connects to real Codex. ROVE_CODEX_MODE=auto prefers an existing shared engine; shared forbids starting one; managed owns a separate process.\nROVE_WORKSPACE_ROOT defaults to the working directory.\n--demo creates a clearly marked protocol fixture."
        );
        return Ok(());
    }
    anyhow::ensure!(
        arguments
            .iter()
            .all(|argument| argument == "--demo" || argument == "--codex"),
        "only --codex, --demo and --help are supported"
    );
    let token = std::env::var("ROVE_TOKEN")
        .context("set ROVE_TOKEN to a private token with at least 16 bytes")?;
    let address: SocketAddr = std::env::var("ROVE_LISTEN")
        .unwrap_or_else(|_| "127.0.0.1:4783".to_owned())
        .parse()
        .context("invalid ROVE_LISTEN")?;
    let path = PathBuf::from(
        std::env::var("ROVE_DATABASE").unwrap_or_else(|_| ".rove/rove.db".to_owned()),
    );
    if let Some(parent) = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
    {
        std::fs::create_dir_all(parent).context("create database directory")?;
    }
    let store =
        StoreHandle::open(path, arguments.iter().any(|argument| argument == "--demo")).await?;
    let codex = if arguments.iter().any(|argument| argument == "--codex") {
        let root = std::env::var("ROVE_WORKSPACE_ROOT")
            .map(PathBuf::from)
            .unwrap_or(std::env::current_dir()?);
        Some(
            CodexHandle::start(store.clone(), root)
                .await
                .context("connect Codex adapter")?,
        )
    } else {
        None
    };
    let router = app_with_codex(store.clone(), &token, codex.clone())?;
    let windows = rove_daemon::start_windows_notify(store.clone(), address);
    let maintenance = rove_daemon::start_maintenance(store.clone())?;
    let hooks = rove_daemon::start_hooks(store.clone()).await?;
    let push = rove_daemon::start_push(store.clone());
    let listener = tokio::net::TcpListener::bind(address)
        .await
        .context("bind listener")?;
    println!(
        "Rove listening on {address}; Web workspace: http://{address}/; Codex adapter enabled: {}",
        codex.is_some()
    );
    let shutdown_store = store.clone();
    axum::serve(listener, router)
        .with_graceful_shutdown(async move {
            shutdown_signal().await;
            shutdown_store.shutdown_streams();
        })
        .await
        .context("serve API")?;
    if let Some(codex) = codex {
        codex.stop().await.context("detach or stop Codex adapter")?;
    }
    let _ = maintenance.await;
    let _ = hooks.await;
    let _ = push.await;
    if let Some(worker) = windows {
        let _ = worker.await;
    }
    store.drain().await.context("drain committed work")?;
    Ok(())
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        if let Ok(mut terminate) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => {},
                _ = terminate.recv() => {},
            }
            return;
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}
