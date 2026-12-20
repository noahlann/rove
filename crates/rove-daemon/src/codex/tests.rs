use super::*;
use std::process::Stdio;
use tokio::process::Command;

async fn actor(path: PathBuf) -> Actor {
    // A local pipe supplies owned process resources; protocol events below are deterministic.
    let mut child = Command::new("cat")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let input = child.stdin.take().unwrap();
    Actor {
        child: Some(child),
        input: transport::NativeInput::Stdio(input),
        store: StoreHandle::open(path, false).await.unwrap(),
        epoch: "epoch-1".into(),
        workspaces: vec![Workspace {
            id: "test".into(),
            name: "Test".into(),
            path: "/tmp".into(),
        }],
        tasks: HashMap::new(),
        image_refs: HashMap::new(),
        pending: HashMap::new(),
        updates: broadcast::channel(32).0,
        serial: 0,
        diagnostic: None,
        deltas: HashMap::new(),
        answers: HashMap::new(),
        shared: false,
        audio_input: false,
        version: "0.175.0".into(),
        hydrated: HashSet::new(),
        subscriptions: HashSet::new(),
        reconnect_at: Instant::now(),
        reconnect_delay: Duration::from_secs(1),
        models: Vec::new(),
        models_at: None,
    }
}

fn command(id: &str) -> WorkCommand {
    WorkCommand {
        attachments: Vec::new(),
        history_generation: None,
        command_id: id.into(),
        runtime_epoch: Some("epoch-1".into()),
        workspace_id: Some("test".into()),
        text: Some("hello".into()),
        turn_id: None,
        decision: Some("approve".into()),
        answers: None,
        model: None,
        effort: None,
        fast: None,
        input: Vec::new(),
        collaboration_mode: None,
        goal: None,
    }
}

async fn created(actor: &mut Actor) {
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(None, None, "create", &command("create"))
        .await
        .unwrap()
    else {
        panic!("new native request expected")
    };
    assert_eq!(message["method"], "thread/start");
    assert!(message["params"].get("serviceTier").is_none());
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(json!({"id":id,"result":{"thread":{"id":"native-1"},"model":"fixture"}}))
        .await
        .unwrap();
}

#[tokio::test]
async fn sandbox_images_require_observed_assistant_markdown_in_this_history() {
    let dir = tempfile::tempdir().unwrap();
    let mut actor = actor(dir.path().join("images.db")).await;
    created(&mut actor).await;
    let id = "native-1";
    let text = concat!(
        "![example](sandbox:/mnt/data/demo/test%20image.png#fragment)\n",
        "[open](sandbox:/mnt/data/demo/other.jpg)\n",
        "`![code](sandbox:/mnt/data/demo/code.png)`\n",
        "![outside](sandbox:/tmp/other.png)\n",
        "![invalid](sandbox:/mnt/data/%2E%2E/secret.png)\n",
        "/mnt/data/demo/not-linked.png"
    );
    actor
        .native_message(json!({"method":"item/completed","params":{
            "threadId":id,"item":{"type":"agentMessage","id":"answer","text":text}
        }}))
        .await
        .unwrap();
    actor
        .native_message(json!({"method":"item/completed","params":{
            "threadId":id,"item":{"type":"userMessage","id":"input","content":[
                {"type":"text","text":"![untrusted](sandbox:/mnt/data/demo/input.png)"}
            ]}
        }}))
        .await
        .unwrap();
    let target = "/mnt/data/demo/test image.png";
    assert!(actor.media_scope(id, target).unwrap().1);
    assert!(actor.media_scope(id, "/mnt/data/demo/other.jpg").unwrap().1);
    for path in [
        "/mnt/data/demo/code.png",
        "/mnt/data/demo/input.png",
        "/mnt/data/demo/not-linked.png",
        "/mnt/data/demo/unknown.png",
        "/tmp/other.png",
        "/mnt/data/../secret.png",
    ] {
        assert!(!actor.media_scope(id, path).unwrap().1);
    }
    actor.reset_history(id).await.unwrap();
    assert!(!actor.media_scope(id, target).unwrap().1);
}

#[tokio::test]
async fn thread_usage_is_a_snapshot_not_an_increment() {
    let dir = tempfile::tempdir().unwrap();
    let mut actor = actor(dir.path().join("usage.db")).await;
    created(&mut actor).await;
    let counts = |input: u64| {
        json!({
            "inputTokens": input, "cachedInputTokens": 3,
            "outputTokens": 5, "reasoningOutputTokens": 2, "totalTokens": input + 5
        })
    };
    let usage = json!({"total":counts(200),"last":counts(12),"modelContextWindow":4096});
    for value in [usage.clone(), usage.clone(), json!({"total":{}})] {
        actor
            .native_message(json!({
                "method":"thread/tokenUsage/updated",
                "params":{"threadId":"native-1","turnId":"turn","tokenUsage":value}
            }))
            .await
            .unwrap();
    }
    let snapshot = serde_json::to_value(&actor.tasks["native-1"]).unwrap();
    assert_eq!(snapshot["token_usage"], usage);
}

#[tokio::test]
async fn failure_survives_empty_completion_and_idle_until_next_turn() {
    let dir = tempfile::tempdir().unwrap();
    let mut actor = actor(dir.path().join("errors.db")).await;
    created(&mut actor).await;
    for (method, mut params) in [
        ("turn/started", json!({"turn":{"id":"t1"}})),
        (
            "error",
            json!({"turnId":"t1","error":{"message":"timeout","additionalDetails":"retry exhausted"}}),
        ),
        (
            "turn/completed",
            json!({"turn":{"id":"t1","status":"failed"}}),
        ),
        ("thread/status/changed", json!({"status":{"type":"idle"}})),
    ] {
        params["threadId"] = json!("native-1");
        actor
            .native_message(json!({"method":method,"params":params}))
            .await
            .unwrap();
    }
    let task = &actor.tasks["native-1"];
    assert_eq!(task.status, "failed");
    assert_eq!(task.error.as_deref(), Some("timeout\nretry exhausted"));
    actor
        .native_message(
            json!({"method":"turn/started","params":{"threadId":"native-1","turn":{"id":"t2"}}}),
        )
        .await
        .unwrap();
    assert!(actor.tasks["native-1"].error.is_none());
}

#[tokio::test]
async fn notification_answers_are_immutable_and_turn_scoped() {
    let dir = tempfile::tempdir().unwrap();
    let mut actor = actor(dir.path().join("answers.db")).await;
    created(&mut actor).await;
    for (turn, text, phase) in [
        ("t1", "[P]\n**第一轮**", "final_answer"),
        ("t2", "第二轮", "final_answer"),
        ("t3", "进度", "commentary"),
    ] {
        actor.native_message(json!({"method":"turn/started","params":{"threadId":"native-1","turn":{"id":turn}}})).await.unwrap();
        actor.native_message(json!({"method":"item/completed","params":{"threadId":"native-1","turnId":turn,"item":{"type":"agentMessage","id":turn,"phase":phase,"text":text}}})).await.unwrap();
        actor.native_message(json!({"method":"turn/completed","params":{"threadId":"native-1","turn":{"id":turn,"status":"completed"}}})).await.unwrap();
    }
    actor
        .store
        .run(|s| {
            let page = s.notifications(i64::MAX, "")?;
            assert_eq!(page.len(), 3);
            for notice in page {
                let current = s.notice_detail(&notice.id, false)?;
                match current["turn_id"].as_str().unwrap() {
                    "t1" => {
                        assert_eq!(notice.summary.as_deref(), Some("第一轮"));
                        assert_eq!(current["answer"], "[P]\n**第一轮**");
                    }
                    "t2" => assert_eq!(current["answer"], "第二轮"),
                    "t3" => assert!(current.get("answer").is_none()),
                    _ => panic!("unexpected turn"),
                }
            }
            Ok(())
        })
        .await
        .unwrap();
}

#[tokio::test]
async fn audio_is_scoped_validated_and_explicitly_enabled() {
    use rove_core::workbench::MessageInput;
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("test.db")).await;
    created(&mut actor).await;
    let source = crate::files::native_image(&actor.store, "native-1", "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=").await.unwrap();
    let id = source.strip_prefix("artifact:").unwrap().to_owned();
    let path = crate::files::Files::new(directory.path().into())
        .path(&id)
        .unwrap();
    let mut input = command("voice");
    input.text = None;
    input.input = vec![MessageInput::Audio {
        file_id: id.clone(),
    }];
    actor.shared = true;
    actor.audio_input = true;
    assert!(
        actor
            .message_input(Some("native-1"), "message", &input)
            .await
            .is_err()
    );
    let pcm = b"RIFF\x26\0\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0\x80\x3e\0\0\0\x7d\0\0\x02\0\x10\0data\x02\0\0\0\0\0";
    std::fs::write(&path, pcm).unwrap();
    actor.audio_input = false;
    assert!(
        actor
            .message_input(Some("native-1"), "message", &input)
            .await
            .is_err()
    );
    actor.audio_input = true;
    assert!(
        actor
            .message_input(Some("other"), "message", &input)
            .await
            .is_err()
    );
    let message = actor
        .message_input(Some("native-1"), "message", &input)
        .await
        .unwrap();
    let wav = path.with_extension("wav");
    assert_eq!(message, vec![json!({"type":"localAudio","path":wav})]);
    assert_eq!(std::fs::read(&wav).unwrap(), pcm);
    assert_eq!(std::fs::read(&path).unwrap(), pcm);
    #[cfg(unix)]
    assert_eq!(
        actor
            .message_input(Some("native-1"), "message", &input)
            .await
            .unwrap(),
        message
    );
    input.turn_id = Some("steer".into());
    assert!(
        actor
            .message_input(Some("native-1"), "message", &input)
            .await
            .is_err()
    );
    crate::files::remove_artifact(path.clone()).await.unwrap();
    assert!(!path.exists() && !wav.exists());
    crate::files::remove_artifact(path).await.unwrap();
}

#[tokio::test]
async fn ordered_images_reach_native_input_and_pin_atomically() {
    use rove_core::workbench::MessageInput;
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("test.db")).await;
    created(&mut actor).await;
    let source = crate::files::native_image(&actor.store, "native-1", "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=").await.unwrap();
    let file = source.strip_prefix("artifact:").unwrap().to_owned();
    let mut input = command("image");
    input.text = None;
    input.input = vec![
        MessageInput::Text {
            text: "Before".into(),
        },
        MessageInput::Image {
            file_id: file.clone(),
        },
        MessageInput::Text {
            text: "After".into(),
        },
    ];
    let Begin::Request { message, .. } = actor
        .begin(Some("native-1".into()), None, "message", &input)
        .await
        .unwrap()
    else {
        panic!("native request expected")
    };
    let parts = message["params"]["input"].as_array().unwrap();
    assert_eq!(parts[0]["text"], "Before");
    assert_eq!(parts[1]["type"], "localImage");
    assert_eq!(parts[2]["text"], "After");
    assert!(parts[1]["path"].as_str().unwrap().ends_with(&file));
    let pinned = file.clone();
    assert!(
        actor
            .store
            .run(move |store| store.cancel_file(&pinned, "native-output"))
            .await
            .is_err()
    );
    input.input.swap(0, 2);
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &input)
            .await,
        Err(CodexError::Conflict(_))
    ));
    actor.tasks.get_mut("native-1").unwrap().status = "idle".into();
    input.command_id = "image-only".into();
    input.input = vec![MessageInput::Image { file_id: file }];
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &input)
            .await
            .unwrap(),
        Begin::Request { .. }
    ));
    input.command_id = "wrong-task".into();
    assert!(
        actor
            .message_input(Some("another-task"), "message", &input)
            .await
            .is_err()
    );
    actor.native_message(json!({"method":"item/completed","params":{"threadId":"native-1","item":{"id":"inline-result","type":"functionCallOutput","name":"image_tool","output":[{"type":"input_image","image_url":"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="}]}}})).await.unwrap();
    assert!(
        matches!(&actor.tasks["native-1"].items.last().unwrap().content[0], rove_core::workbench::MessageContent::Image { source } if source.starts_with("artifact:"))
    );
}

#[tokio::test]
async fn desktop_question_reply_closes_the_live_bar_and_stays_closed_on_replay() {
    let dir = tempfile::tempdir().unwrap();
    let mut actor = actor(dir.path().join("test.db")).await;
    created(&mut actor).await;
    actor.shared = true;
    let id = "native-1";
    actor
        .native_message(
            json!({"method":"turn/started","params":{"threadId":id,"turn":{"id":"live"}}}),
        )
        .await
        .unwrap();
    let question =
        json!({"type":"agentMessage","id":"call","questions":[{"title":"[P]\nEthan，确认？"}]});
    let reply = |call: &str, title: &str| {
        let key = json!(["request_user_input_async", call, 0]).to_string();
        let body = json!([{"questionItemId":key,"question":title,"answer":"确认"}]);
        json!({"type":"userMessage","id":"reply","content":[{"type":"text","text":
            format!("<send_user_message_question_reply>\n{body}\n</send_user_message_question_reply>")}]})
    };
    let answer = reply("call", "[P] Ethan，确认？");
    actor.async_input(id, "live", &question).await.unwrap();
    actor.async_input(id, "older", &answer).await.unwrap();
    actor
        .async_input(id, "live", &reply("different", "[P] Ethan，确认？"))
        .await
        .unwrap();
    actor
        .async_input(id, "live", &reply("call", "[P] Ethan，取消？"))
        .await
        .unwrap();
    assert_eq!(actor.tasks[id].requests.len(), 1);
    let mut updates = actor.updates.subscribe();
    actor
        .native_message(json!({"method":"item/completed","params":{
            "threadId":id, "turnId":"live","item":answer
        }}))
        .await
        .unwrap();
    assert!(actor.tasks[id].requests.is_empty());
    let mut closed = false;
    let mut resolved = false;
    while let Ok(update) = updates.try_recv() {
        let frame: Value = serde_json::from_str(&update.frame).unwrap();
        closed |= frame["event"]["type"] == "state" && frame["event"]["requests"] == json!([]);
        resolved |= frame["notification"]["status"] == "resolved";
    }
    assert!(closed && resolved);
    let page = json!({"data":[
        {"turnId":"live","completedAtMs":1,"item":question},
        {"turnId":"live","completedAtMs":2,"item":answer}
    ]});
    actor.restore_questions(id, "live", &page).await.unwrap();
    assert!(actor.tasks[id].requests.is_empty());
    actor.async_input(id, "live", &question).await.unwrap();
    actor.restore_questions(id, "live", &page).await.unwrap();
    assert!(actor.tasks[id].requests.is_empty());
}

#[tokio::test]
async fn async_questions_restore_partial_answers_and_steer_only_the_active_turn() {
    let dir = tempfile::tempdir().unwrap();
    let mut actor = actor(dir.path().join("test.db")).await;
    created(&mut actor).await;
    actor.shared = true;
    let id = "native-1";
    actor
        .native_message(json!({"method":"turn/started","params":{"threadId":id,"turn":{"id":"t"}}}))
        .await
        .unwrap();
    let item = json!({"type":"agentMessage","id":"call","text":"请选择","questions":[
        {"title":"first","options":["a","b"]},{"title":"second","options":["x","y"]}
    ]});
    let event =
        json!({"method":"item/completed","params":{"threadId":id,"turnId":"t","item":item}});
    actor.native_message(event.clone()).await.unwrap();
    actor.native_message(event).await.unwrap();
    assert_eq!(actor.tasks[id].requests.len(), 1);
    let key = json!(["request_user_input_async", "call", 0]).to_string();
    let reply = json!([{"question":"first","answer":"a","questionItemId":key}]);
    let msg = json!({"type":"userMessage","id":"user","content":[{"type":"text","text":format!("<send_user_message_question_reply>\n{reply}\n</send_user_message_question_reply>")}]});
    actor
        .native_message(
            json!({"method":"item/completed","params":{"threadId":id,"turnId":"t","item":msg}}),
        )
        .await
        .unwrap();
    assert_eq!(
        actor.tasks[id].requests[0]
            .questions
            .as_array()
            .unwrap()
            .len(),
        1
    );
    actor.tasks.get_mut(id).unwrap().requests.clear();
    actor.restore_questions(id,"t",&json!({"data":[
        {"item":msg,"completedAtMs":2,"turnId":"t"},{"item":item,"completedAtMs":1,"turnId":"t"}
    ]})).await.unwrap();
    let second = json!(["request_user_input_async", "call", 1]).to_string();
    let request = actor.tasks[id].requests[0].clone();
    assert_eq!(request.questions[0]["id"], second);
    let mut input = command("reply");
    input.answers = Some(json!({(second.clone()):{"answers":["x"]}}));
    let Begin::Request {
        id: rpc,
        message,
        pending,
    } = actor
        .begin(
            Some(id.into()),
            Some(request.id.clone()),
            "decision",
            &input,
        )
        .await
        .unwrap()
    else {
        panic!()
    };
    assert_eq!(message["method"], "turn/steer");
    assert_eq!(message["params"]["expectedTurnId"], "t");
    assert_eq!(
        super::questions::replies(
            &json!({"type":"userMessage","content":message["params"]["input"]})
        )[0]["questionItemId"],
        second
    );
    actor.pending.insert(rpc.clone(), *pending);
    actor
        .native_message(json!({"id":rpc,"result":{}}))
        .await
        .unwrap();
    assert!(actor.tasks[id].requests.is_empty());
    input.command_id = "late".into();
    assert!(
        actor
            .begin(Some(id.into()), Some(request.id), "decision", &input)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn astra_uses_advertised_effort_and_fast_tier_with_explicit_clear() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("astra.db")).await;
    let model = "gpt6.3-astra";
    let catalog = management::catalog_model(&json!({
        "model":model, "isDefault":true,
        "supportedReasoningEfforts":[{"reasoningEffort":"persistant"},{"reasoningEffort":"extended"}],
        "serviceTiers":[{"id":"priority","name":"Fast"}]
    }));
    assert_eq!(catalog["efforts"][0]["reasoningEffort"], "persistant");
    assert_eq!(catalog["fast_tier"], "priority");
    assert_eq!(
        management::catalog_model(&json!({"additionalSpeedTiers":["fast"]}))["fast_tier"],
        "fast"
    );
    let mut create = command("astra-new");
    create.model = Some(model.into());
    create.effort = Some("persistant".into());
    create.fast = Some(true);
    assert!(actor.begin(None, None, "create", &create).await.is_err());
    actor.models.push(catalog);
    let Begin::Request {
        id,
        message,
        pending,
    } = actor.begin(None, None, "create", &create).await.unwrap()
    else {
        panic!("expected thread/start")
    };
    assert_eq!(
        message["params"]["config"]["model_reasoning_effort"],
        "persistant"
    );
    assert_eq!(message["params"]["serviceTier"], "priority");
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(
            json!({"id":id,"result":{"thread":{"id":"native-1"},"model":model,
        "reasoningEffort":"persistant","serviceTier":"priority"}}),
        )
        .await
        .unwrap();
    assert_eq!(
        actor.tasks["native-1"].service_tier.as_deref(),
        Some("priority")
    );
    actor.shared = true;
    let task = Some("native-1".to_owned());
    let mut change = command("astra-off");
    change.fast = Some(false);
    let Begin::Request {
        id,
        message,
        pending,
    } = actor
        .begin(task.clone(), None, "settings", &change)
        .await
        .unwrap()
    else {
        panic!("expected settings")
    };
    assert_eq!(message["params"].get("serviceTier"), Some(&Value::Null));
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();
    assert!(actor.tasks["native-1"].service_tier.is_none());
    change.command_id = "astra-on".into();
    change.fast = Some(true);
    change.effort = Some("persistant".into());
    let Begin::Request {
        id,
        message,
        pending,
    } = actor
        .begin(task.clone(), None, "settings", &change)
        .await
        .unwrap()
    else {
        panic!("expected settings")
    };
    assert_eq!(message["params"]["effort"], "persistant");
    assert_eq!(message["params"]["serviceTier"], "priority");
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(
            json!({"method":"thread/settings/updated","params":{"threadId":"native-1",
        "threadSettings":{"model":model,"effort":"extended","serviceTier":null}}}),
        )
        .await
        .unwrap();
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();
    assert_eq!(actor.tasks["native-1"].effort.as_deref(), Some("extended"));
    assert!(actor.tasks["native-1"].service_tier.is_none());
    change.command_id = "astra-turn".into();
    let Begin::Request { message, .. } = actor
        .begin(task.clone(), None, "message", &change)
        .await
        .unwrap()
    else {
        panic!("expected turn")
    };
    assert_eq!(message["params"]["effort"], "persistant");
    assert_eq!(message["params"]["serviceTier"], "priority");
    let mut steer = command("invalid-steer");
    steer.fast = Some(false);
    steer.turn_id = Some("turn".into());
    let active = actor.tasks.get_mut("native-1").unwrap();
    active.turn_id = steer.turn_id.clone();
    active.status = "running".into();
    assert!(actor.begin(task, None, "message", &steer).await.is_err());
}

#[tokio::test]
async fn settings_can_change_during_execution_without_overwriting_a_later_desktop_update() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("test.db")).await;
    created(&mut actor).await;
    actor.shared = true;
    actor.native_message(json!({"method":"turn/started","params":{"threadId":"native-1","turn":{"id":"active"}}})).await.unwrap();
    let mut change = command("settings-1");
    change.model = Some("alternate".into());
    change.effort = Some("high".into());
    change.collaboration_mode = Some("plan".into());
    let Begin::Request {
        id,
        message,
        pending,
    } = actor
        .begin(Some("native-1".into()), None, "settings", &change)
        .await
        .unwrap()
    else {
        panic!("settings RPC expected")
    };
    assert_eq!(message["method"], "thread/settings/update");
    assert_eq!(
        message["params"]["collaborationMode"]["settings"]["reasoning_effort"],
        "high"
    );
    assert_eq!(message["params"]["model"], "alternate");
    actor.pending.insert(id.clone(), *pending);
    actor.native_message(json!({"method":"thread/settings/updated","params":{"threadId":"native-1",
        "threadSettings":{"model":"desktop","effort":"low","collaborationMode":{"mode":"default"}}}})).await.unwrap();
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();
    let task = &actor.tasks["native-1"];
    assert_eq!(task.model, "desktop");
    assert_eq!(task.effort.as_deref(), Some("low"));
    assert_eq!(task.collaboration_mode.as_deref(), Some("default"));
    assert_eq!(task.turn_id.as_deref(), Some("active"));
    assert_eq!(task.status, "running");
}

#[tokio::test]
async fn compact_is_fenced_native_and_does_not_replace_history() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("compact.db")).await;
    created(&mut actor).await;
    let task = Some("native-1".to_owned());
    let mut compact = command("compact");
    compact.text = None;
    let generation = actor.tasks["native-1"].history_generation.clone();
    compact.history_generation = Some(generation.clone());
    actor.shared = false;
    assert!(matches!(
        actor.begin(task.clone(), None, "compact", &compact).await,
        Err(CodexError::Unavailable(_))
    ));
    actor.shared = true;
    compact.history_generation = None;
    assert!(matches!(
        actor.begin(task.clone(), None, "compact", &compact).await,
        Err(CodexError::Conflict(_))
    ));
    compact.history_generation = Some(generation.clone());
    actor.tasks.get_mut("native-1").unwrap().status = "running".into();
    assert!(matches!(
        actor.begin(task.clone(), None, "compact", &compact).await,
        Err(CodexError::Conflict(_))
    ));
    actor.tasks.get_mut("native-1").unwrap().status = "idle".into();
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(task.clone(), None, "compact", &compact)
        .await
        .unwrap()
    else {
        panic!("expected native compaction")
    };
    assert_eq!(message["method"], "thread/compact/start");
    assert_eq!(message["params"], json!({"threadId":"native-1"}));
    actor.pending.insert(id.clone(), *pending);
    assert!(matches!(
        actor.begin(task.clone(), None, "compact", &compact).await,
        Ok(Begin::Joining(_))
    ));
    let mut other = compact.clone();
    other.command_id = "second-compact".to_owned();
    assert!(matches!(
        actor.begin(task.clone(), None, "compact", &other).await,
        Err(CodexError::Conflict(_))
    ));
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();
    assert!(matches!(
        actor.begin(task, None, "compact", &compact).await,
        Ok(Begin::Existing(receipt)) if receipt.status == "native_accepted"
    ));
    assert_eq!(actor.tasks["native-1"].history_generation, generation);
    actor.close_native().await;
}

#[tokio::test]
async fn plan_and_goal_use_native_protocol_and_preserve_goal_events() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("test.db")).await;
    created(&mut actor).await;
    actor.shared = true;
    let mut plan = command("plan");
    plan.collaboration_mode = Some("plan".into());
    let Begin::Request { message, .. } = actor
        .begin(Some("native-1".into()), None, "message", &plan)
        .await
        .unwrap()
    else {
        panic!("native request expected")
    };
    assert_eq!(message["params"]["collaborationMode"]["mode"], "plan");
    assert_eq!(
        message["params"]["collaborationMode"]["settings"]["model"],
        "fixture"
    );
    assert!(message["params"]["collaborationMode"]["settings"]["developer_instructions"].is_null());
    let mut goal = command("goal");
    goal.goal = Some(conversation::GoalUpdate {
        objective: Some("Build fixture".into()),
        status: Some("active".into()),
        token_budget: Some(5000),
    });
    let Begin::Request { message, .. } = actor
        .begin(Some("native-1".into()), None, "goal-set", &goal)
        .await
        .unwrap()
    else {
        panic!("native request expected")
    };
    assert_eq!(message["method"], "thread/goal/set");
    assert_eq!(message["params"]["origin"], "user");
    assert_eq!(message["params"]["tokenBudget"], 5000);
    actor.native_message(json!({"method":"thread/goal/updated","params":{"threadId":"native-1","goal":{"objective":"Build fixture","status":"paused","tokenBudget":5000,"tokensUsed":21,"timeUsedSeconds":3,"createdAt":1,"updatedAt":2}}})).await.unwrap();
    assert_eq!(
        actor.tasks["native-1"].goal.as_ref().unwrap().tokens_used,
        21
    );
    actor.native_message(json!({"method":"thread/settings/updated","params":{"threadId":"native-1","threadSettings":{"collaborationMode":{"mode":"plan"}}}})).await.unwrap();
    assert_eq!(
        actor.tasks["native-1"].collaboration_mode.as_deref(),
        Some("plan")
    );
    actor
        .native_message(json!({"method":"thread/goal/cleared","params":{"threadId":"native-1"}}))
        .await
        .unwrap();
    assert!(actor.tasks["native-1"].goal.is_none());
    let stored = actor
        .store
        .run(|store| store.managed_tasks())
        .await
        .unwrap();
    assert!(stored[0].goal.is_none());
    goal.command_id = "invalid-goal".into();
    goal.goal.as_mut().unwrap().token_budget = Some(-1);
    assert!(
        actor
            .begin(Some("native-1".into()), None, "goal-set", &goal)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn journal_deduplicates_native_operations_and_fences_stale_epochs() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("test.db")).await;
    created(&mut actor).await;
    let Begin::Existing(receipt) = actor
        .begin(None, None, "create", &command("create"))
        .await
        .unwrap()
    else {
        panic!("must not create a second engine")
    };
    assert_eq!(receipt.task_id.as_deref(), Some("native-1"));
    let mut changed = command("create");
    changed.workspace_id = Some("changed".into());
    assert!(matches!(
        actor.begin(None, None, "create", &changed).await,
        Err(CodexError::Conflict(_))
    ));
    let mut stale = command("message");
    stale.runtime_epoch = Some("old".into());
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &stale)
            .await,
        Err(CodexError::Conflict(_))
    ));
    let Begin::Request { id, pending, .. } = actor
        .begin(
            Some("native-1".into()),
            None,
            "message",
            &command("message"),
        )
        .await
        .unwrap()
    else {
        panic!("new turn expected")
    };
    actor.pending.insert(id.clone(), *pending);
    assert!(matches!(
        actor
            .begin(
                Some("native-1".into()),
                None,
                "message",
                &command("message")
            )
            .await
            .unwrap(),
        Begin::Joining(_)
    ));
    actor
        .native_message(json!({"id":id,"result":{"turn":{"id":"turn-1"}}}))
        .await
        .unwrap();
    assert!(matches!(
        actor
            .begin(
                Some("native-1".into()),
                None,
                "message",
                &command("message")
            )
            .await
            .unwrap(),
        Begin::Existing(_)
    ));
    actor.close_native().await;
}

#[tokio::test]
async fn parallel_native_requests_resolve_independently_and_decisions_are_not_replayed() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("test.db")).await;
    created(&mut actor).await;
    for id in [1, 2] {
        actor.native_message(json!({"id":id,"method":"item/commandExecution/requestApproval","params":{"threadId":"native-1","turnId":"turn-1","itemId":format!("item-{id}"),"command":"pwd","cwd":"/tmp"}})).await.unwrap();
    }
    assert_eq!(actor.tasks["native-1"].requests.len(), 2);
    assert!(matches!(
        actor
            .begin(
                Some("native-1".into()),
                Some("n:1".into()),
                "decision",
                &command("approve")
            )
            .await
            .unwrap(),
        Begin::Request { .. }
    ));
    let Begin::Existing(receipt) = actor
        .begin(
            Some("native-1".into()),
            Some("n:1".into()),
            "decision",
            &command("approve"),
        )
        .await
        .unwrap()
    else {
        panic!("must not resend native response")
    };
    assert_eq!(receipt.status, "dispatching");
    assert!(matches!(
        actor
            .begin(
                Some("native-1".into()),
                Some("n:1".into()),
                "decision",
                &command("competitor")
            )
            .await,
        Err(CodexError::Conflict(_))
    ));
    actor.native_message(json!({"method":"serverRequest/resolved","params":{"threadId":"native-1","requestId":1}})).await.unwrap();
    assert_eq!(actor.tasks["native-1"].requests.len(), 1);
    assert_eq!(actor.tasks["native-1"].requests[0].id, "n:2");
    let Begin::Existing(receipt) = actor
        .begin(
            Some("native-1".into()),
            Some("n:1".into()),
            "decision",
            &command("approve"),
        )
        .await
        .unwrap()
    else {
        panic!("stored native resolution expected")
    };
    assert_eq!(receipt.status, "native_accepted");
    actor.disconnect("test restart").await;
    assert_eq!(actor.tasks["native-1"].status, "offline");
    assert_eq!(actor.tasks["native-1"].requests[0].status, "unavailable");
    assert_eq!(
        actor.tasks["native-1"].summary().pending_count,
        0,
        "unavailable requests stay visible without inviting a stale decision"
    );
    actor.close_native().await;
}

#[cfg(unix)]
#[tokio::test]
async fn shared_socket_attaches_without_starting_an_engine_and_history_stays_read_only() {
    use futures_util::{SinkExt, StreamExt};
    use tokio::net::UnixListener;
    use tokio_tungstenite::{accept_async, tungstenite::Message};
    let directory = tempfile::tempdir().unwrap();
    let socket = directory.path().join("native.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let calls = Arc::new(std::sync::Mutex::new(Vec::<(String, Value)>::new()));
    let recorded = calls.clone();
    let server = tokio::spawn(async move {
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            let mut connection = accept_async(stream).await.unwrap();
            while let Some(Ok(Message::Text(text))) = connection.next().await {
                let message: Value = serde_json::from_str(&text).unwrap();
                let Some(method) = message["method"].as_str() else {
                    continue;
                };
                recorded
                    .lock()
                    .unwrap()
                    .push((method.into(), message["params"].clone()));
                if method == "initialized" {
                    continue;
                }
                let id = message["params"]["threadId"]
                    .as_str()
                    .unwrap_or("native-live");
                let thread = json!({"id":id,"name":"Existing terminal","cwd":"/tmp","updatedAt":1,"status":{"type":if id=="native-live" {"active"} else {"notLoaded"}},"turns":[]});
                let result = match method {
                    "initialize" => json!({"userAgent":"codex/fixture"}),
                    "thread/loaded/list" => json!({"data":["native-live"]}),
                    "thread/read" => json!({"thread":thread}),
                    "thread/goal/get" => json!({"goal":null}),
                    "thread/resume" => {
                        assert_eq!(message["params"].as_object().unwrap().len(), 2);
                        assert_eq!(message["params"]["excludeTurns"], true);
                        assert_eq!(
                            id, "native-live",
                            "viewing offline history must never start an execution"
                        );
                        connection.send(Message::Text(json!({"id":70,"method":"item/commandExecution/requestApproval","params":{"threadId":id,"turnId":"turn-live","itemId":"tool-live","command":"pwd","cwd":"/tmp"}}).to_string().into())).await.unwrap();
                        json!({"thread":thread,"model":"fixture"})
                    }
                    "thread/items/list" if message["params"]["cursor"] == "older-page" => {
                        json!({"data":[{"completedAtMs":1,"item":{"type":"agentMessage","id":"older","text":"![result](sandbox:/mnt/data/old.png)"}}]})
                    }
                    "thread/items/list" => {
                        json!({"data":[{"turnId":"turn-live","completedAtMs":1,"item":{"type":"agentMessage","id":"public","text":"Saved public answer"}},{"turnId":"turn-live","item":{"type":"reasoning","id":"private","text":"not public"}}],"nextCursor":"older-page"})
                    }
                    "thread/turns/list" => {
                        json!({"data":[{"id":"turn-live","status":"inProgress","items":[]}]})
                    }
                    "thread/list" => {
                        assert_eq!(message["params"]["useStateDbOnly"], true);
                        json!({"data":[{"id":"native-past","cwd":"/tmp","preview":"Past conversation","updatedAt":1}]})
                    }
                    _ => panic!("unexpected native operation {method}"),
                };
                connection
                    .send(Message::Text(
                        json!({"id":message["id"],"result":result})
                            .to_string()
                            .into(),
                    ))
                    .await
                    .unwrap();
            }
        }
    });
    let connection = transport::Connection::shared(&socket, "0.177.1")
        .await
        .unwrap();
    let mut native = connection.receiver;
    let mut actor = actor(directory.path().join("shared.db")).await;
    actor.close_native().await;
    actor.child = None;
    actor.input = connection.input;
    actor.shared = true;
    actor.epoch = connection.epoch;
    actor.discover(&mut native).await.unwrap();
    actor.hydrate("native-live", &mut native).await.unwrap();
    let task = &actor.tasks["native-live"];
    assert_eq!(task.origin, "existing");
    assert_eq!(task.status, "running");
    assert_eq!(task.turn_id.as_deref(), Some("turn-live"));
    assert_eq!(task.requests.len(), 1);
    assert!(task.items.iter().all(|item| item.id != "private"));
    actor.hydrate("native-past", &mut native).await.unwrap();
    assert_eq!(actor.tasks["native-past"].origin, "history");
    assert_eq!(actor.tasks["native-past"].status, "offline");
    assert!(
        !actor
            .media_scope("native-live", "/mnt/data/old.png")
            .unwrap()
            .1
    );
    actor
        .history_items("native-live", Some("older-page".into()), &mut native)
        .await
        .unwrap();
    assert!(
        actor
            .media_scope("native-live", "/mnt/data/old.png")
            .unwrap()
            .1
    );
    assert!(
        !actor
            .media_scope("native-past", "/mnt/data/old.png")
            .unwrap()
            .1
    );
    actor
        .history_page(None, None, false, &mut native)
        .await
        .unwrap();
    actor.close_native().await;
    actor.disconnect("fixture connection lost").await;
    let mut observer = actor.updates.subscribe();
    let reconnected = transport::Connection::shared(&socket, "0.190.0-fixture")
        .await
        .unwrap();
    actor.reconnect(reconnected, &mut native).await.unwrap();
    assert_eq!(actor.version, "0.190.0-fixture");
    let mut resync = false;
    while let Ok(update) = observer.try_recv() {
        resync |= update.frame.as_str().contains("native_reconnected");
    }
    assert!(
        resync,
        "a transport gap must explicitly resynchronize observers"
    );
    assert!(actor.diagnostic.is_none());
    actor.close_native().await;
    assert!(!calls.lock().unwrap().iter().any(|(method, _)| matches!(
        method.as_str(),
        "thread/start" | "turn/start" | "turn/interrupt"
    )));
    server.abort();
}

#[tokio::test]
async fn shared_steer_requires_the_exact_running_turn() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("steer.db")).await;
    created(&mut actor).await;
    actor.shared = true;
    let task = actor.tasks.get_mut("native-1").unwrap();
    task.status = "running".into();
    task.turn_id = Some("native-turn".into());
    let mut stale = command("stale-steer");
    stale.turn_id = Some("old-turn".into());
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &stale)
            .await,
        Err(CodexError::Conflict(_))
    ));
    let mut current = command("steer");
    current.turn_id = Some("native-turn".into());
    let Begin::Request { message, .. } = actor
        .begin(Some("native-1".into()), None, "message", &current)
        .await
        .unwrap()
    else {
        panic!("steer request expected")
    };
    assert_eq!(message["method"], "turn/steer");
    assert_eq!(message["params"]["expectedTurnId"], "native-turn");
    assert_eq!(actor.tasks["native-1"].status, "running");
    actor.close_native().await;
}

#[tokio::test]
async fn fresh_shared_thread_does_not_read_a_missing_rollout_or_dispatch_a_second_pending_message()
{
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("fresh.db")).await;
    actor.shared = true;
    created(&mut actor).await;
    assert!(actor.hydrated.contains("native-1"));
    assert!(actor.subscriptions.contains("native-1"));
    let Begin::Request { id, pending, .. } = actor
        .begin(Some("native-1".into()), None, "message", &command("first"))
        .await
        .unwrap()
    else {
        panic!("first prompt expected")
    };
    actor.pending.insert(id, *pending);
    actor
        .metadata(
            &json!({"id":"native-1","cwd":"/tmp","status":{"type":"idle"}}),
            true,
        )
        .unwrap();
    assert_eq!(actor.tasks["native-1"].status, "starting");
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &command("second"))
            .await,
        Err(CodexError::Conflict(_))
    ));
    actor.close_native().await;
}

#[tokio::test]
async fn shared_requests_show_native_only_interactions_and_do_not_claim_the_winning_decision() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("requests.db")).await;
    actor.shared = true;
    created(&mut actor).await;
    actor.native_message(json!({"id":1,"method":"item/tool/requestUserInput","params":{"threadId":"native-1","turnId":"turn-1","questions":[{"id":"secret","question":"Credential","isSecret":true}]}})).await.unwrap();
    let request = &actor.tasks["native-1"].requests[0];
    assert_eq!(request.kind, "native_only");
    assert!(request.questions.is_null());
    assert!(projection::decision_result(request, &command("secret-response")).is_err());
    actor.native_message(json!({"id":2,"method":"item/commandExecution/requestApproval","params":{"threadId":"native-1","turnId":"turn-1","itemId":"tool","command":"pwd"}})).await.unwrap();
    actor
        .begin(
            Some("native-1".into()),
            Some("n:2".into()),
            "decision",
            &command("decision"),
        )
        .await
        .unwrap();
    actor.native_message(json!({"method":"serverRequest/resolved","params":{"threadId":"native-1","requestId":2}})).await.unwrap();
    let Begin::Existing(receipt) = actor
        .begin(
            Some("native-1".into()),
            Some("n:2".into()),
            "decision",
            &command("decision"),
        )
        .await
        .unwrap()
    else {
        panic!("stored receipt expected")
    };
    assert_eq!(receipt.status, "native_resolved");
    actor.close_native().await;
}

#[tokio::test]
async fn cold_resume_keeps_native_identity_and_invalidates_commands_from_the_old_execution() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("resume.db")).await;
    actor.shared = true;
    created(&mut actor).await;
    actor
        .native_message(json!({"method":"thread/closed","params":{"threadId":"native-1"}}))
        .await
        .unwrap();
    let previous = actor.tasks["native-1"].runtime_epoch.clone();
    let mut resume = command("resume");
    resume.runtime_epoch = Some(previous.clone());
    let Begin::Request {
        id,
        message,
        pending,
    } = actor
        .begin(Some("native-1".into()), None, "resume", &resume)
        .await
        .unwrap()
    else {
        panic!("explicit native resume expected")
    };
    assert_eq!(message["method"], "thread/resume");
    actor.pending.insert(id.clone(), *pending);
    actor.native_message(json!({"id":id,"result":{"thread":{"id":"native-1","cwd":"/tmp","status":{"type":"idle"}},"model":"fixture"}})).await.unwrap();
    let fresh = actor.tasks["native-1"].runtime_epoch.clone();
    assert_ne!(fresh, previous);
    let mut stale = command("stale");
    stale.runtime_epoch = Some(previous);
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &stale)
            .await,
        Err(CodexError::Conflict(_))
    ));
    let mut next = command("next");
    next.runtime_epoch = Some(fresh);
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &next)
            .await,
        Ok(Begin::Request { .. })
    ));
    actor.close_native().await;
}

#[tokio::test]
async fn native_archive_removes_the_active_projection_and_persists_the_archived_state() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("archive.db")).await;
    actor.shared = true;
    created(&mut actor).await;
    let mut observer = actor.updates.subscribe();
    actor
        .native_message(json!({"method":"thread/archived","params":{"threadId":"native-1"}}))
        .await
        .unwrap();
    assert!(!actor.tasks.contains_key("native-1"));
    let update = observer.recv().await.unwrap();
    assert!(update.frame.as_str().contains("archived"));
    let saved = actor
        .store
        .run(|store| store.managed_tasks())
        .await
        .unwrap();
    assert_eq!(saved[0].status, "archived");
    assert!(!actor.subscriptions.contains("native-1"));
    actor.close_native().await;
}

#[tokio::test]
async fn observing_a_new_engine_clears_the_previous_disconnect_and_turn() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("epoch.db")).await;
    created(&mut actor).await;
    let task = actor.tasks.get_mut("native-1").unwrap();
    task.runtime_epoch = "history-old-engine".into();
    task.error = Some("Rove detached".into());
    task.turn_id = Some("old-turn".into());
    task.history_cursor = Some("old-history".into());
    actor
        .metadata(
            &json!({"id":"native-1","cwd":"/tmp","status":{"type":"active"}}),
            true,
        )
        .unwrap();
    let task = &actor.tasks["native-1"];
    assert_eq!(task.status, "running");
    assert!(task.error.is_none());
    assert!(task.turn_id.is_none());
    assert!(task.history_cursor.is_none());
    actor.close_native().await;
}

#[tokio::test]
async fn management_commands_deduplicate_and_unarchive_does_not_resume_execution() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("management.db")).await;
    actor.shared = true;
    created(&mut actor).await;
    let mut rename = command("rename");
    rename.text = Some("Renamed session".into());
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(Some("native-1".into()), None, "rename", &rename)
        .await
        .unwrap()
    else {
        panic!("rename RPC")
    };
    assert_eq!(message["method"], "thread/name/set");
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();
    assert_eq!(actor.tasks["native-1"].title, "Renamed session");
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "rename", &rename)
            .await
            .unwrap(),
        Begin::Existing(_)
    ));
    rename.text = Some("Changed payload".into());
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "rename", &rename)
            .await,
        Err(CodexError::Conflict(_))
    ));
    actor.tasks.get_mut("native-1").unwrap().status = "running".into();
    assert!(matches!(
        actor
            .begin(
                Some("native-1".into()),
                None,
                "archive",
                &command("archive")
            )
            .await,
        Err(CodexError::Conflict(_))
    ));
    actor.tasks.get_mut("native-1").unwrap().status = "idle".into();
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(
            Some("native-1".into()),
            None,
            "archive",
            &command("archive"),
        )
        .await
        .unwrap()
    else {
        panic!("archive RPC")
    };
    assert_eq!(message["method"], "thread/archive");
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();
    assert!(!actor.tasks.contains_key("native-1"));
    actor
        .metadata(
            &json!({"id":"native-1","cwd":"/tmp","name":"Renamed session"}),
            false,
        )
        .unwrap();
    let mut restore = command("unarchive");
    restore.runtime_epoch = Some(actor.tasks["native-1"].runtime_epoch.clone());
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(Some("native-1".into()), None, "unarchive", &restore)
        .await
        .unwrap()
    else {
        panic!("unarchive RPC")
    };
    assert_eq!(message["method"], "thread/unarchive");
    actor.pending.insert(id.clone(), *pending);
    actor.native_message(json!({"id":id,"result":{"thread":{"id":"native-1","cwd":"/tmp","name":"Renamed session"}}})).await.unwrap();
    assert_eq!(actor.tasks["native-1"].status, "offline");
    assert!(!actor.subscriptions.contains("native-1"));
    assert!(actor.tasks["native-1"].turn_id.is_none());
    actor.close_native().await;
}

#[tokio::test]
async fn review_and_delete_use_native_management_methods() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("review-delete.db")).await;
    actor.shared = true;
    created(&mut actor).await;

    let review = command("review");
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(Some("native-1".into()), None, "review", &review)
        .await
        .unwrap()
    else {
        panic!("review RPC")
    };
    assert_eq!(message["method"], "review/start");
    assert_eq!(message["params"]["threadId"], "native-1");
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();

    let delete = command("delete");
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(Some("native-1".into()), None, "delete", &delete)
        .await
        .unwrap()
    else {
        panic!("delete RPC")
    };
    assert_eq!(message["method"], "thread/delete");
    assert_eq!(message["params"]["threadId"], "native-1");
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(json!({"id":id,"result":{}}))
        .await
        .unwrap();
    assert!(!actor.tasks.contains_key("native-1"));
    actor.close_native().await;
}

#[tokio::test]
async fn model_overrides_are_explicit_and_cannot_change_during_steer() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("model.db")).await;
    created(&mut actor).await;
    let mut selected = command("model-turn");
    selected.model = Some("fixture-model".into());
    selected.effort = Some("high".into());
    let Begin::Request { message, .. } = actor
        .begin(Some("native-1".into()), None, "message", &selected)
        .await
        .unwrap()
    else {
        panic!("turn RPC")
    };
    assert_eq!(message["params"]["model"], "fixture-model");
    assert_eq!(message["params"]["effort"], "high");
    let saved = actor
        .store
        .run(|store| store.managed_command("model-turn"))
        .await
        .unwrap()
        .unwrap()
        .1;
    assert_eq!(
        actor.current_receipt(saved).status,
        "uncertain",
        "untracked delivery cannot remain dispatching"
    );
    actor.shared = true;
    let task = actor.tasks.get_mut("native-1").unwrap();
    task.status = "running".into();
    task.turn_id = Some("turn".into());
    selected.command_id = "steer-model".into();
    selected.turn_id = Some("turn".into());
    assert!(matches!(
        actor
            .begin(Some("native-1".into()), None, "message", &selected)
            .await,
        Err(CodexError::Conflict(_))
    ));
    actor.close_native().await;
}

#[tokio::test]
async fn workspace_accepts_unregistered_directories_and_validates_the_host_path() {
    let dir = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let root = dir.path().to_str().unwrap();
    std::fs::create_dir(dir.path().join("project")).unwrap();
    let roots = [Workspace {
        id: "w".into(),
        name: "ws".into(),
        path: root.into(),
    }];
    let other = outside.path().to_str().unwrap();
    assert_eq!(
        resolve_workspace(&roots, &format!("dir:{other}"))
            .await
            .unwrap()
            .path,
        other
    );
    assert_eq!(resolve_workspace(&[], "dir:/").await.unwrap().path, "/");
    assert_eq!(resolve_workspace(&roots, "w").await.unwrap().path, root);
    assert_eq!(
        resolve_workspace(&roots, &format!("dir:{root}/project"))
            .await
            .unwrap()
            .name,
        "project"
    );
    std::fs::write(dir.path().join("file"), b"text").unwrap();
    for invalid in [
        "dir:relative".into(),
        format!("dir:{root}/file"),
        format!("dir:{root}/../"),
        format!("dir:{root}/missing"),
    ] {
        assert!(resolve_workspace(&roots, &invalid).await.is_err());
    }
}

#[tokio::test]
async fn workspace_registry_persists_and_can_remove_a_missing_directory() {
    let directory = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let path = workspace
        .path()
        .canonicalize()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let mut actor = actor(directory.path().join("workspaces.db")).await;
    actor.workspaces.push(Workspace {
        id: "builtin".into(),
        name: "Builtin".into(),
        path: "/".into(),
    });
    actor
        .change_workspace("Registered".into(), path.clone(), false)
        .await
        .unwrap();
    assert_eq!(actor.workspaces.len(), 3);
    let saved = actor
        .store
        .run(|store| store.setting("workspaces"))
        .await
        .unwrap()
        .unwrap();
    let saved: Vec<Workspace> = serde_json::from_str(&saved).unwrap();
    assert_eq!(saved[0].path, path);
    assert!(
        actor
            .change_workspace("".into(), "/tmp".into(), true)
            .await
            .is_err()
    );
    workspace.close().unwrap();
    actor.change_workspace("".into(), path, true).await.unwrap();
    assert_eq!(actor.workspaces.len(), 2);
    assert_eq!(
        actor
            .store
            .run(|store| store.setting("workspaces"))
            .await
            .unwrap()
            .as_deref(),
        Some("[]")
    );
    actor.close_native().await;
}

#[tokio::test]
async fn history_replacement_invalidates_old_requests_and_commands_and_fork_has_a_new_identity() {
    let directory = tempfile::tempdir().unwrap();
    let mut actor = actor(directory.path().join("history.db")).await;
    actor.shared = true;
    created(&mut actor).await;
    let old_epoch = actor.tasks["native-1"].runtime_epoch.clone();
    let mut revert = command("revert");
    revert.turn_id = Some("turn-2".into());
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(Some("native-1".into()), None, "revert", &revert)
        .await
        .unwrap()
    else {
        panic!("revert RPC")
    };
    assert_eq!(message["params"]["beforeTurnId"], "turn-2");
    actor.pending.insert(id.clone(), *pending);
    actor
        .native_message(json!({"id":id,"result":{"thread":{"id":"native-1"}}}))
        .await
        .unwrap();
    assert_ne!(actor.tasks["native-1"].runtime_epoch, old_epoch);
    assert!(!actor.tasks["native-1"].history_generation.is_empty());
    assert!(matches!(
        actor
            .begin(
                Some("native-1".into()),
                None,
                "message",
                &command("old-message")
            )
            .await,
        Err(CodexError::Conflict(_))
    ));
    let mut fork = command("fork");
    fork.runtime_epoch = Some(actor.tasks["native-1"].runtime_epoch.clone());
    let Begin::Request {
        id,
        pending,
        message,
    } = actor
        .begin(Some("native-1".into()), None, "fork", &fork)
        .await
        .unwrap()
    else {
        panic!("fork RPC")
    };
    assert_eq!(message["method"], "thread/fork");
    actor.pending.insert(id.clone(), *pending);
    actor.native_message(json!({"id":id,"result":{"thread":{"id":"native-branch","cwd":"/tmp","status":{"type":"idle"}},"model":"fixture"}})).await.unwrap();
    assert!(actor.tasks.contains_key("native-branch"));
    assert!(actor.tasks.contains_key("native-1"));
    assert!(
        actor.tasks["native-branch"]
            .history_generation
            .starts_with("fork-")
    );
    actor.close_native().await;
}
