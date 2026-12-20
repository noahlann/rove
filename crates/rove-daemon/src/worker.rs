use crate::{ApiError, now_ms};
use axum::{extract::ws::Utf8Bytes, http::StatusCode};
use rove_core::{DecisionCommand, EventPayload, Session, SessionEvent};
use rove_store::{CommittedEvent, DecisionReceipt, EventBatch, Store, StoreError};
use std::{path::PathBuf, sync::Arc};
use tokio::sync::{broadcast, mpsc, oneshot, watch};

const STORE_QUEUE_CAPACITY: usize = 128;
pub(crate) const LIVE_QUEUE_CAPACITY: usize = 64;
type Job = Box<dyn FnOnce(&mut Store) + Send>;

pub(crate) struct LiveUpdate {
    pub session_id: String,
    pub frame: Utf8Bytes,
}

#[derive(Clone)]
pub struct StoreHandle {
    pub(crate) root: Arc<PathBuf>,
    sender: mpsc::Sender<Job>,
    updates: broadcast::Sender<Arc<LiveUpdate>>,
    pub(crate) workbench: broadcast::Sender<Arc<crate::codex::Update>>,
    pub(crate) desktop: broadcast::Sender<(String, i64)>,
    pub(crate) notice_sound: watch::Sender<bool>,
    pub(crate) push: Option<Arc<crate::push::PushKit>>,
    pub(crate) prompts: Arc<crate::permissions::Prompts>,
    pub(crate) shutdown: watch::Sender<bool>,
}

impl StoreHandle {
    pub async fn open(path: PathBuf, demo: bool) -> anyhow::Result<Self> {
        let path = if path.as_os_str() == ":memory:" {
            path
        } else {
            std::path::absolute(path)?
        };
        let root = Arc::new(
            path.parent()
                .filter(|path| !path.as_os_str().is_empty())
                .unwrap_or(std::path::Path::new("."))
                .to_path_buf(),
        );
        let (sender, mut receiver) = mpsc::channel::<Job>(STORE_QUEUE_CAPACITY);
        let (ready_tx, ready_rx) = oneshot::channel();
        std::thread::Builder::new()
            .name("rove-sqlite".into())
            .spawn(move || {
                let result = Store::open(path).and_then(|mut store| {
                    store.expire_native_prompts()?;
                    if demo {
                        match store.session("session-demo") {
                            Ok(_) => {}
                            Err(StoreError::NotFound) => {
                                let now = now_ms();
                                let session = rove_core::demo_session();
                                store.create_session(&session, now)?;
                                store.append(&SessionEvent {
                                    sequence: 1,
                                    session_id: session.id,
                                    runtime_epoch: session.runtime_epoch,
                                    recorded_at_ms: now,
                                    payload: EventPayload::RequestOpened {
                                        request: rove_core::demo_request(now),
                                    },
                                })?;
                            }
                            Err(error) => return Err(error),
                        }
                    }
                    let sound = store
                        .setting("notification_preferences")?
                        .and_then(|v| serde_json::from_str::<serde_json::Value>(&v).ok())
                        .and_then(|p| p["notify_sound"].as_bool())
                        .unwrap_or(true);
                    Ok((store, sound))
                });
                match result {
                    Ok((mut store, sound)) => {
                        if ready_tx.send(Ok(sound)).is_err() {
                            return;
                        }
                        while let Some(job) = receiver.blocking_recv() {
                            job(&mut store);
                        }
                    }
                    Err(error) => {
                        let _ = ready_tx.send(Err(error.to_string()));
                    }
                }
            })?;
        let sound = ready_rx
            .await
            .map_err(|_| anyhow::anyhow!("database worker ended during startup"))?
            .map_err(anyhow::Error::msg)?;
        let (updates, _) = broadcast::channel(LIVE_QUEUE_CAPACITY);
        let (shutdown, _) = watch::channel(false);
        Ok(Self {
            root,
            workbench: broadcast::channel(32).0,
            desktop: broadcast::channel(16).0,
            notice_sound: watch::channel(sound).0,
            push: crate::push::PushKit::load()?.map(Arc::new),
            prompts: Default::default(),
            sender,
            updates,
            shutdown,
        })
    }

    pub(crate) fn notification_frame(&self, notice: &rove_store::WebNotification) -> Utf8Bytes {
        let id = &notice.id;
        let ready = notice
            .created_at_ms
            .saturating_add(if notice.status == "open" { 0 } else { 2000 });
        if self.desktop.receiver_count() > 0 && id.len() <= 4096 {
            let _ = self.desktop.send((id.to_owned(), ready));
        }
        let mut frame = serde_json::json!({"type":"notification","notification":notice});
        frame["notification"]["notify_sound"] = (*self.notice_sound.borrow()).into();
        frame.to_string().into()
    }

    pub(crate) async fn run<T, F>(&self, operation: F) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(&mut Store) -> Result<T, StoreError> + Send + 'static,
    {
        let (reply_tx, reply_rx) = oneshot::channel();
        self.sender
            .try_send(Box::new(move |store| {
                let _ = reply_tx.send(operation(store));
            }))
            .map_err(|error| match error {
                mpsc::error::TrySendError::Full(_) => ApiError::new(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "overloaded",
                    "Database queue is full; retry the same command ID",
                ),
                mpsc::error::TrySendError::Closed(_) => ApiError::new(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "store_closed",
                    "Database worker is unavailable",
                ),
            })?;
        reply_rx
            .await
            .map_err(|_| {
                ApiError::new(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "store_closed",
                    "Database worker ended before replying",
                )
            })?
            .map_err(ApiError::from)
    }

    pub(crate) async fn subscribe(
        &self,
        id: String,
    ) -> Result<(Session, broadcast::Receiver<Arc<LiveUpdate>>), ApiError> {
        let updates = self.updates.clone();
        self.run(move |store| {
            // Both the fence and snapshot run in the same queue as commits and publication.
            let receiver = updates.subscribe();
            Ok((store.session(&id)?, receiver))
        })
        .await
    }

    pub(crate) async fn decide(
        &self,
        id: String,
        command: DecisionCommand,
    ) -> Result<DecisionReceipt, ApiError> {
        let updates = self.updates.clone();
        self.run(move |store| {
            let (receipt, committed) = store.queue_decision_committed(&id, &command, now_ms())?;
            if let Some(event) = committed {
                publish(&updates, event);
            }
            Ok(receipt)
        })
        .await
    }

    pub async fn append_batch(&self, batch: EventBatch) -> Result<usize, ApiError> {
        if *self.shutdown.borrow() {
            return Err(ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "shutting_down",
                "Service is shutting down",
            ));
        }
        let updates = self.updates.clone();
        self.run(move |store| {
            let committed = store.append_prepared(batch)?;
            let count = committed.len();
            for event in committed {
                publish(&updates, event);
            }
            Ok(count)
        })
        .await
    }

    /// Stop observers without making any claim about a native agent's lifetime.
    pub fn shutdown_streams(&self) {
        self.shutdown.send_replace(true);
    }

    /// After producers and HTTP have stopped, finish all queued transactions.
    pub async fn drain(&self) -> Result<(), ApiError> {
        let (reply, ready) = oneshot::channel();
        self.sender
            .send(Box::new(move |_| {
                let _ = reply.send(());
            }))
            .await
            .map_err(|_| {
                ApiError::new(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "store_closed",
                    "Database worker is unavailable",
                )
            })?;
        ready.await.map_err(|_| {
            ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "store_closed",
                "Database worker ended before drain",
            )
        })
    }
}

fn publish(updates: &broadcast::Sender<Arc<LiveUpdate>>, committed: CommittedEvent) {
    let _ = updates.send(Arc::new(LiveUpdate {
        session_id: committed.event.session_id,
        frame: format!("{{\"type\":\"event\",\"event\":{}}}", committed.json).into(),
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[tokio::test]
    async fn saturated_queue_rejects_new_work_and_drain_waits_for_accepted_jobs() {
        let handle = StoreHandle::open(":memory:".into(), false).await.unwrap();
        let (entered, ready) = oneshot::channel();
        let (release, held) = std::sync::mpsc::channel();
        handle
            .sender
            .try_send(Box::new(move |_| {
                let _ = entered.send(());
                let _ = held.recv_timeout(std::time::Duration::from_secs(3));
            }))
            .unwrap();
        ready.await.unwrap();
        let count = Arc::new(AtomicUsize::new(0));
        for _ in 0..STORE_QUEUE_CAPACITY {
            let count = count.clone();
            handle
                .sender
                .try_send(Box::new(move |_| {
                    count.fetch_add(1, Ordering::SeqCst);
                }))
                .unwrap();
        }
        let failure = handle.run(|_| Ok(())).await.unwrap_err();
        assert_eq!(failure.status, StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(failure.body.code, "overloaded");
        release.send(()).unwrap();
        handle.drain().await.unwrap();
        assert_eq!(count.load(Ordering::SeqCst), STORE_QUEUE_CAPACITY);
    }

    #[tokio::test]
    async fn shutdown_rejects_ingestion_without_committing_an_event() {
        let handle = StoreHandle::open(":memory:".into(), true).await.unwrap();
        handle.shutdown_streams();
        let batch = EventBatch::new(vec![SessionEvent {
            sequence: 2,
            session_id: "session-demo".into(),
            runtime_epoch: "runtime-demo-1".into(),
            recorded_at_ms: 10,
            payload: EventPayload::OutputDelta {
                text: "late".into(),
            },
        }])
        .unwrap();
        let failure = handle.append_batch(batch).await.unwrap_err();
        assert_eq!(failure.body.code, "shutting_down");
        handle.drain().await.unwrap();
        assert_eq!(
            handle
                .run(|store| store.session("session-demo"))
                .await
                .unwrap()
                .last_seq,
            1
        );
    }
}
