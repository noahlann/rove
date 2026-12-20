use super::*;
use crate::{StoreHandle, app};
use axum::{
    Router,
    body::Body,
    http::{Request, header::AUTHORIZATION},
};
use futures_util::{SinkExt, StreamExt};
use http_body_util::BodyExt;
use rove_core::{EventPayload, SessionEvent};
use rove_store::EventBatch;
use tokio::{
    net::{TcpListener, TcpStream},
    sync::oneshot,
    task::JoinHandle,
};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Message as WireMessage, client::IntoClientRequest},
};
use tower::ServiceExt;

const TOKEN: &str = "test-token-1234567890";
type Client = WebSocketStream<MaybeTlsStream<TcpStream>>;

struct Server {
    url: String,
    router: Router,
    store: StoreHandle,
    stop: Option<oneshot::Sender<()>>,
    task: Option<JoinHandle<()>>,
    _directory: tempfile::TempDir,
}

impl Server {
    async fn start() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let store = StoreHandle::open(directory.path().join("test.db"), true)
            .await
            .unwrap();
        let router = app(store.clone(), TOKEN).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}/v1/events", listener.local_addr().unwrap());
        let (stop, stopped) = oneshot::channel();
        let shutdown_store = store.clone();
        let service = router.clone();
        let task = tokio::spawn(async move {
            axum::serve(listener, service)
                .with_graceful_shutdown(async move {
                    let _ = stopped.await;
                    shutdown_store.shutdown_streams();
                })
                .await
                .unwrap();
        });
        Self {
            url,
            router,
            store,
            stop: Some(stop),
            task: Some(task),
            _directory: directory,
        }
    }

    async fn connect(&self) -> Client {
        let (mut client, _) = connect_async(&self.url).await.unwrap();
        send(&mut client, json!({"type": "authenticate", "token": TOKEN})).await;
        assert_eq!(receive(&mut client).await["type"], "authenticated");
        client
    }

    async fn decision(&self, id: &str, decision: &str) -> (StatusCode, Value) {
        let response = self.router.clone().oneshot(Request::builder()
            .uri("/v1/sessions/session-demo/decisions").method("POST")
            .header(AUTHORIZATION, format!("Bearer {TOKEN}"))
            .header("content-type", "application/json")
            .body(Body::from(json!({"command_id": id, "runtime_epoch": "runtime-demo-1", "request_id": "approval-demo-1", "revision": 1, "decision": {"type": decision}}).to_string())).unwrap()
        ).await.unwrap();
        let status = response.status();
        let body = response.into_body().collect().await.unwrap().to_bytes();
        (status, serde_json::from_slice(&body).unwrap())
    }

    async fn append(&self, from: u64, through: u64) {
        let events = (from..=through)
            .map(|sequence| SessionEvent {
                sequence,
                session_id: "session-demo".into(),
                runtime_epoch: "runtime-demo-1".into(),
                recorded_at_ms: 10,
                payload: EventPayload::OutputDelta {
                    text: format!("event {sequence}\n"),
                },
            })
            .collect::<Vec<_>>();
        for chunk in events.chunks(64) {
            assert_eq!(
                self.store
                    .append_batch(EventBatch::new(chunk.to_vec()).unwrap())
                    .await
                    .unwrap(),
                chunk.len()
            );
        }
    }

    async fn finish(mut self) {
        self.stop.take().unwrap().send(()).unwrap();
        timeout(Duration::from_secs(3), self.task.take().unwrap())
            .await
            .unwrap()
            .unwrap();
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.store.shutdown_streams();
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}

async fn send(client: &mut Client, value: Value) {
    client
        .send(WireMessage::Text(value.to_string().into()))
        .await
        .unwrap();
}

async fn receive(client: &mut Client) -> Value {
    timeout(Duration::from_secs(3), async {
        loop {
            match client.next().await.unwrap().unwrap() {
                WireMessage::Text(text) => return serde_json::from_str(&text).unwrap(),
                WireMessage::Ping(bytes) => client.send(WireMessage::Pong(bytes)).await.unwrap(),
                message => panic!("unexpected message: {message:?}"),
            }
        }
    })
    .await
    .expect("server response deadline")
}

async fn subscribe(client: &mut Client, after: Option<u64>) {
    let mut subscription =
        json!({"type": "subscribe", "protocol_major": 1, "session_id": "session-demo"});
    if let Some(after) = after {
        subscription["after"] = json!(after.to_string());
        subscription["runtime_epoch"] = json!("runtime-demo-1");
    }
    send(client, subscription).await;
}

#[tokio::test]
async fn revoking_one_device_closes_its_existing_stream_and_preserves_other_observers() {
    let server = Server::start().await;
    let token_hash = crate::identity::hash("device-token-1234567890");
    server
        .store
        .run(move |store| {
            store.create_ticket("ticket", "read", 100, 1)?;
            store.exchange_ticket("ticket", &token_hash, "browser", "Browser", 2)
        })
        .await
        .unwrap();
    let (mut device, _) = connect_async(&server.url).await.unwrap();
    send(
        &mut device,
        json!({"type":"authenticate","token":"device-token-1234567890"}),
    )
    .await;
    assert_eq!(receive(&mut device).await["scope"], "read");
    let mut admin = server.connect().await;
    subscribe(&mut device, None).await;
    subscribe(&mut admin, None).await;
    assert_eq!(receive(&mut device).await["type"], "snapshot");
    assert_eq!(receive(&mut admin).await["type"], "snapshot");
    let response = server
        .router
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/devices/browser/revoke")
                .header(AUTHORIZATION, format!("Bearer {TOKEN}"))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    timeout(Duration::from_secs(3), async {
        while let Some(message) = device.next().await {
            if matches!(message.unwrap(), WireMessage::Close(_)) {
                return;
            }
        }
    })
    .await
    .expect("revoked stream closes promptly");
    server.append(2, 2).await;
    loop {
        if receive(&mut admin).await["type"] == "event" {
            break;
        }
    }
    drop(device);
    drop(admin);
    server.finish().await;
}

#[tokio::test]
async fn websocket_requires_token_and_rejects_cross_origin_handshakes() {
    let server = Server::start().await;
    let (mut client, _) = connect_async(&server.url).await.unwrap();
    send(
        &mut client,
        json!({"type": "authenticate", "token": "wrong"}),
    )
    .await;
    assert_eq!(receive(&mut client).await["code"], "unauthorized");
    let mut request = server.url.clone().into_client_request().unwrap();
    request
        .headers_mut()
        .insert(ORIGIN, "https://unrelated.invalid".parse().unwrap());
    let failure = connect_async(request).await.unwrap_err();
    let tokio_tungstenite::tungstenite::Error::Http(response) = failure else {
        panic!("expected rejected upgrade")
    };
    assert_eq!(response.status(), StatusCode::FORBIDDEN);
    server.finish().await;
}

#[tokio::test]
async fn committed_approval_is_live_once_and_retry_keeps_the_original_receipt() {
    let server = Server::start().await;
    let mut client = server.connect().await;
    subscribe(&mut client, None).await;
    let snapshot = receive(&mut client).await;
    assert_eq!(snapshot["type"], "snapshot");
    assert_eq!(snapshot["session"]["last_seq"], "1");
    assert_eq!(receive(&mut client).await["type"], "caught_up");
    let (status, receipt) = server.decision("stable-id", "approve").await;
    assert_eq!(status, StatusCode::ACCEPTED);
    let event = receive(&mut client).await;
    assert_eq!(event["event"]["sequence"], "2");
    assert_eq!(event["event"]["payload"]["type"], "decision_queued");
    assert_eq!(
        server.decision("stable-id", "approve").await,
        (status, receipt)
    );
    assert_eq!(
        server.decision("stable-id", "reject").await.1["code"],
        "command_conflict"
    );
    assert_eq!(
        server.decision("competitor", "reject").await.1["code"],
        "already_decided"
    );
    server.append(3, 3).await;
    assert_eq!(receive(&mut client).await["event"]["sequence"], "3");
    server.finish().await;
}

#[tokio::test]
async fn reconnect_replays_multiple_bounded_pages_then_continues_live() {
    let server = Server::start().await;
    server.append(2, 201).await;
    let mut client = server.connect().await;
    subscribe(&mut client, Some(1)).await;
    let mut sequences = Vec::new();
    let mut pages = 0;
    loop {
        let message = receive(&mut client).await;
        if message["type"] == "caught_up" {
            assert_eq!(message["cursor"], "201");
            break;
        }
        assert_eq!(message["type"], "events");
        assert!(message["items"].as_array().unwrap().len() <= 64);
        assert!(message.to_string().len() <= rove_store::MAX_BATCH_BYTES);
        for event in message["items"].as_array().unwrap() {
            sequences.push(event["sequence"].as_str().unwrap().parse::<u64>().unwrap());
        }
        pages += 1;
    }
    assert_eq!(sequences, (2..=201).collect::<Vec<_>>());
    assert_eq!(pages, 4);
    server.append(202, 202).await;
    assert_eq!(receive(&mut client).await["event"]["sequence"], "202");
    server.finish().await;
}

#[tokio::test]
async fn snapshot_subscribe_race_never_loses_the_concurrent_commit() {
    let server = Server::start().await;
    for sequence in 2..=13 {
        let mut client = server.connect().await;
        tokio::join!(
            subscribe(&mut client, None),
            server.append(sequence, sequence)
        );
        let snapshot = receive(&mut client).await;
        let fence = snapshot["session"]["last_seq"]
            .as_str()
            .unwrap()
            .parse::<u64>()
            .unwrap();
        assert!(fence == sequence - 1 || fence == sequence);
        assert_eq!(receive(&mut client).await["type"], "caught_up");
        if fence < sequence {
            assert_eq!(
                receive(&mut client).await["event"]["sequence"],
                sequence.to_string()
            );
        }
        client.close(None).await.unwrap();
    }
    server.finish().await;
}

#[tokio::test]
async fn stale_runtime_future_cursor_and_wrong_protocol_are_explicit() {
    let server = Server::start().await;
    for (fields, code) in [
        (
            json!({"runtime_epoch": "old", "after": "0"}),
            "stale_runtime",
        ),
        (
            json!({"runtime_epoch": "runtime-demo-1", "after": "9"}),
            "invalid_cursor",
        ),
        (json!({"after": "0"}), "invalid_cursor"),
        (json!({"protocol_major": 99}), "incompatible_protocol"),
    ] {
        let mut client = server.connect().await;
        let mut message =
            json!({"type": "subscribe", "protocol_major": 1, "session_id": "session-demo"});
        message
            .as_object_mut()
            .unwrap()
            .extend(fields.as_object().unwrap().clone());
        send(&mut client, message).await;
        assert_eq!(receive(&mut client).await["code"], code);
    }
    server.finish().await;
}

#[tokio::test]
async fn lagged_observer_does_not_block_commits_or_other_observers() {
    let server = Server::start().await;
    let (_, mut slow) = server.store.subscribe("session-demo".into()).await.unwrap();
    server.append(2, 66).await;
    assert!(matches!(
        slow.recv().await,
        Err(broadcast::error::RecvError::Lagged(_))
    ));
    let mut healthy = server.connect().await;
    subscribe(&mut healthy, None).await;
    assert_eq!(receive(&mut healthy).await["session"]["last_seq"], "66");
    receive(&mut healthy).await;
    server.append(67, 67).await;
    assert_eq!(receive(&mut healthy).await["event"]["sequence"], "67");
    server.finish().await;
}

#[tokio::test]
async fn rejected_batch_never_reaches_live_subscribers() {
    let server = Server::start().await;
    let (_, mut updates) = server.store.subscribe("session-demo".into()).await.unwrap();
    let batch = [2, 4].map(|sequence| SessionEvent {
        sequence,
        session_id: "session-demo".into(),
        runtime_epoch: "runtime-demo-1".into(),
        recorded_at_ms: 10,
        payload: EventPayload::OutputDelta {
            text: "atomic".into(),
        },
    });
    assert!(
        server
            .store
            .append_batch(EventBatch::new(batch.to_vec()).unwrap())
            .await
            .is_err()
    );
    assert!(matches!(
        updates.try_recv(),
        Err(broadcast::error::TryRecvError::Empty)
    ));
    server.append(2, 2).await;
    assert!(updates.recv().await.unwrap().frame.contains("event 2"));
    server.finish().await;
}

#[tokio::test]
async fn connection_budget_includes_unauthenticated_sockets_and_shutdown_closes_them() {
    let server = Server::start().await;
    let mut clients = Vec::new();
    for _ in 0..HANDSHAKES {
        clients.push(connect_async(&server.url).await.unwrap().0);
    }
    let failure = connect_async(&server.url).await.unwrap_err();
    let tokio_tungstenite::tungstenite::Error::Http(response) = failure else {
        panic!("expected overloaded upgrade")
    };
    assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
    server.finish().await;
    for mut client in clients {
        let frame = timeout(Duration::from_secs(1), client.next())
            .await
            .unwrap();
        assert!(matches!(frame, Some(Ok(WireMessage::Close(_))) | None));
    }
}

#[tokio::test]
async fn multiple_computers_accept_the_same_set_of_independent_clients() {
    let machines = [Server::start().await, Server::start().await];
    let mut clients = Vec::new();
    for (index, server) in machines.iter().enumerate() {
        for phone in 0..12 {
            let token = format!("fixture-device-{phone}-server-{index}");
            let hash = crate::identity::hash(&token);
            let id = format!("phone-{phone}");
            server
                .store
                .run(move |store| {
                    store.create_ticket(&id, "read", 100, 1)?;
                    store.exchange_ticket(&id, &hash, &id, "Phone", 2)
                })
                .await
                .unwrap();
            let (mut client, _) = connect_async(&server.url).await.unwrap();
            send(&mut client, json!({"type":"authenticate","token":token})).await;
            assert_eq!(receive(&mut client).await["scope"], "read");
            subscribe(&mut client, None).await;
            assert_eq!(receive(&mut client).await["type"], "snapshot");
            clients.push(client);
        }
    }
    for server in machines {
        server.finish().await;
    }
}

#[test]
fn subscriptions_are_reserved_per_pairing_and_released_on_close() {
    let streams = Streams::default();
    let first = Some("first".to_owned());
    let mut active = (0..STREAMS_PER_DEVICE)
        .map(|_| streams.reserve(&first).unwrap())
        .collect::<Vec<_>>();
    assert!(streams.reserve(&first).is_none());
    assert!(streams.reserve(&Some("second".to_owned())).is_some());
    active.pop();
    assert!(streams.reserve(&first).is_some());
    drop(active);
    assert!(streams.0.lock().unwrap().is_empty());
}

#[tokio::test]
async fn debug_assets_are_available_without_exposing_session_data() {
    let server = Server::start().await;
    for (path, content_type) in [
        ("/debug/", "text/html"),
        ("/debug/app.js", "text/javascript"),
        ("/debug/style.css", "text/css"),
    ] {
        let response = server
            .router
            .clone()
            .oneshot(Request::builder().uri(path).body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert!(
            response.headers()["content-type"]
                .to_str()
                .unwrap()
                .starts_with(content_type)
        );
        assert_eq!(response.headers()["cache-control"], "no-store");
        assert!(response.headers().contains_key("content-security-policy"));
        let body = response.into_body().collect().await.unwrap().to_bytes();
        assert!(!String::from_utf8_lossy(&body).contains(TOKEN));
    }
    server.finish().await;
}
