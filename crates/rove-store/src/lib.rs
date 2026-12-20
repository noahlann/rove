use rove_core::{
    DecisionCommand, DomainError, EventPayload, Session, SessionEvent, SessionSummary,
};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};
use std::{path::Path, time::Duration};
use thiserror::Error;

pub const MAX_EVENT_BYTES: usize = 16 * 1024;
pub const MAX_BATCH_BYTES: usize = 256 * 1024;
pub const MAX_BATCH_EVENTS: usize = 64;
mod files;
mod management;
mod operations;
mod push;
pub use files::StoredFile;
pub use management::{Device, NoticeCleanup, WebNotification};
pub use push::PushJob;

/// The exact serialized record committed to SQLite, reusable by live subscribers.
pub struct CommittedEvent {
    pub event: SessionEvent,
    pub json: String,
}

/// Validated before entering the database queue: at most 64 records / 256 KiB.
pub struct EventBatch {
    records: Vec<CommittedEvent>,
}

impl EventBatch {
    pub fn new(events: Vec<SessionEvent>) -> Result<Self, StoreError> {
        if events.is_empty() || events.len() > MAX_BATCH_EVENTS {
            return Err(StoreError::InvalidLimit);
        }
        let mut bytes = 0usize;
        let mut records = Vec::with_capacity(events.len());
        for event in events {
            let json = encode_event(&event)?;
            bytes += json.len();
            if bytes > MAX_BATCH_BYTES {
                return Err(DomainError::PayloadTooLarge.into());
            }
            records.push(CommittedEvent { event, json });
        }
        Ok(Self { records })
    }
}

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("session not found")]
    NotFound,
    #[error("command ID was already used for a different payload")]
    CommandConflict,
    #[error("invalid page limit")]
    InvalidLimit,
    #[error("resource budget exhausted: {0}")]
    Capacity(&'static str),
    #[error("sequence exceeds SQLite's supported integer range")]
    SequenceOverflow,
    #[error(transparent)]
    Domain(#[from] DomainError),
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("database schema {0} is newer than this application")]
    NewerSchema(i64),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DecisionReceipt {
    pub command_id: String,
    pub request_id: String,
    #[serde(with = "rove_core::sequence")]
    pub sequence: u64,
    pub status: String,
}

pub struct Store {
    connection: Connection,
}

impl Store {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, StoreError> {
        let connection = Connection::open(path)?;
        connection.busy_timeout(Duration::from_millis(250))?;
        connection.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;",
        )?;
        let version: i64 = connection.pragma_query_value(None, "user_version", |row| row.get(0))?;
        match version {
            0 => {
                let transaction = connection.unchecked_transaction()?;
                transaction.execute_batch(include_str!("../migrations/001_initial.sql"))?;
                transaction
                    .execute_batch(include_str!("../migrations/002_managed_workbench.sql"))?;
                transaction.commit()?;
            }
            1 => {
                let transaction = connection.unchecked_transaction()?;
                transaction
                    .execute_batch(include_str!("../migrations/002_managed_workbench.sql"))?;
                transaction.commit()?;
            }
            2..=10 => {}
            value => return Err(StoreError::NewerSchema(value)),
        }
        if version < 3 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/003_management.sql"))?;
            transaction.commit()?;
        }
        if version < 4 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/004_files.sql"))?;
            transaction.commit()?;
        }
        if version < 5 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/005_operations.sql"))?;
            transaction.commit()?;
        }
        if version < 6 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/006_delivery.sql"))?;
            transaction.commit()?;
        }
        if version < 7 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/007_hooks.sql"))?;
            transaction.commit()?;
        }
        if version < 8 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/008_push.sql"))?;
            transaction.commit()?;
        }
        if version < 9 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/009_notice_answers.sql"))?;
            transaction.commit()?;
        }
        if version < 10 {
            let transaction = connection.unchecked_transaction()?;
            transaction.execute_batch(include_str!("../migrations/010_notice_context.sql"))?;
            transaction.commit()?;
        }
        Ok(Self { connection })
    }

    pub fn managed_tasks(&self) -> Result<Vec<rove_core::workbench::TaskView>, StoreError> {
        let mut query = self
            .connection
            .prepare("SELECT snapshot FROM managed_tasks ORDER BY updated_at_ms DESC LIMIT 32")?;
        let rows = query.query_map([], |row| row.get::<_, String>(0))?;
        rows.map(|row| Ok(serde_json::from_str(&row?)?)).collect()
    }

    pub fn save_managed_task(
        &mut self,
        task: &rove_core::workbench::TaskView,
    ) -> Result<(), StoreError> {
        let snapshot = serde_json::to_string(task)?;
        if snapshot.len() > 2 * 1024 * 1024 {
            return Err(DomainError::PayloadTooLarge.into());
        }
        let transaction = self.connection.transaction()?;
        transaction.execute("INSERT INTO managed_tasks(task_id, updated_at_ms, snapshot) VALUES (?1, ?2, ?3) ON CONFLICT(task_id) DO UPDATE SET updated_at_ms=excluded.updated_at_ms, snapshot=excluded.snapshot", params![task.id, task.updated_at_ms, snapshot])?;
        if matches!(task.status.as_str(), "offline" | "archived") {
            transaction.execute("UPDATE workbench_notifications SET status='obsolete' WHERE task_id=?1 AND status='open'", [&task.id])?;
        }
        transaction.commit()?;
        Ok(())
    }

    pub fn managed_command(
        &self,
        id: &str,
    ) -> Result<Option<(String, rove_core::workbench::WorkReceipt)>, StoreError> {
        let record: Option<(String, String)> = self
            .connection
            .query_row(
                "SELECT payload, receipt FROM managed_commands WHERE command_id=?1",
                [id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        record
            .map(|(payload, receipt)| Ok((payload, serde_json::from_str(&receipt)?)))
            .transpose()
    }

    pub fn accept_managed_command(
        &mut self,
        epoch: &str,
        payload: &str,
        receipt: &rove_core::workbench::WorkReceipt,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let count: i64 = self.connection.query_row(
            "SELECT COUNT(*) FROM managed_commands WHERE task_id IS ?1",
            [receipt.task_id.as_deref()],
            |row| row.get(0),
        )?;
        if count >= 512 || payload.len() > 16 * 1024 {
            return Err(DomainError::PayloadTooLarge.into());
        }
        let transaction = self.connection.transaction()?;
        transaction.execute("INSERT INTO managed_commands(command_id,runtime_epoch,task_id,payload,receipt,accepted_at_ms) VALUES (?1,?2,?3,?4,?5,?6)", params![receipt.command_id, epoch, receipt.task_id, payload, serde_json::to_string(receipt)?, now_ms])?;
        let value: serde_json::Value =
            serde_json::from_str(payload).unwrap_or(serde_json::Value::Null);
        let mut files = std::collections::HashSet::new();
        for file in value["command"]["attachments"]
            .as_array()
            .into_iter()
            .flatten()
        {
            files.insert(file.as_str().ok_or(StoreError::InvalidLimit)?);
        }
        for part in value["command"]["input"].as_array().into_iter().flatten() {
            if matches!(part["type"].as_str(), Some("image" | "file" | "audio")) {
                files.insert(part["file_id"].as_str().ok_or(StoreError::InvalidLimit)?);
            }
        }
        for id in files {
            let valid:bool=transaction.query_row("SELECT EXISTS(SELECT 1 FROM files WHERE id=?1 AND task_id IS ?2 AND state='ready')",params![id,receipt.task_id],|row|row.get(0))?;
            if !valid {
                return Err(StoreError::CommandConflict);
            }
            transaction.execute(
                "INSERT INTO file_references(file_id,command_id) VALUES (?1,?2)",
                params![id, receipt.command_id],
            )?;
        }
        transaction.commit()?;
        Ok(())
    }

    pub fn finish_managed_command(
        &mut self,
        receipt: &rove_core::workbench::WorkReceipt,
    ) -> Result<(), StoreError> {
        self.connection.execute(
            "UPDATE managed_commands SET task_id=?2, receipt=?3 WHERE command_id=?1",
            params![
                receipt.command_id,
                receipt.task_id,
                serde_json::to_string(receipt)?
            ],
        )?;
        Ok(())
    }

    pub fn create_session(&mut self, session: &Session, now_ms: i64) -> Result<(), StoreError> {
        self.connection.execute(
            "INSERT INTO sessions(session_id, runtime_epoch, machine_id, project, agent, phase, has_pending, last_seq, updated_at_ms, projection) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![session.id, session.runtime_epoch, session.machine_id, session.project, session.agent, serde_json::to_string(&session.phase)?, session.pending.is_some(), sql_sequence(session.last_seq)?, now_ms, serde_json::to_string(session)?],
        )?;
        Ok(())
    }

    pub fn session(&self, id: &str) -> Result<Session, StoreError> {
        read_session(&self.connection, id)
    }

    pub fn sessions(&self, limit: usize) -> Result<Vec<SessionSummary>, StoreError> {
        if !(1..=100).contains(&limit) {
            return Err(StoreError::InvalidLimit);
        }
        let mut query = self.connection.prepare_cached("SELECT session_id, machine_id, project, agent, runtime_epoch, last_seq, phase, has_pending FROM sessions ORDER BY updated_at_ms DESC, session_id LIMIT ?1")?;
        let rows = query.query_map([limit as i64], |row| {
            let phase: String = row.get(6)?;
            let phase = serde_json::from_str(&phase).map_err(|error| {
                rusqlite::Error::FromSqlConversionFailure(
                    6,
                    rusqlite::types::Type::Text,
                    Box::new(error),
                )
            })?;
            Ok(SessionSummary {
                id: row.get(0)?,
                machine_id: row.get(1)?,
                project: row.get(2)?,
                agent: row.get(3)?,
                runtime_epoch: row.get(4)?,
                last_seq: row.get::<_, i64>(5)? as u64,
                phase,
                has_pending: row.get(7)?,
            })
        })?;
        rows.map(|row| row.map_err(StoreError::from)).collect()
    }

    pub fn events(
        &self,
        id: &str,
        after: u64,
        limit: usize,
    ) -> Result<Vec<SessionEvent>, StoreError> {
        if !(1..=200).contains(&limit) {
            return Err(StoreError::InvalidLimit);
        }
        let exists: bool = self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM sessions WHERE session_id=?1)",
            [id],
            |row| row.get(0),
        )?;
        if !exists {
            return Err(StoreError::NotFound);
        }
        let mut query = self.connection.prepare_cached("SELECT payload FROM events WHERE session_id=?1 AND sequence>?2 ORDER BY sequence LIMIT ?3")?;
        let rows = query.query_map(params![id, sql_sequence(after)?, limit as i64], |row| {
            row.get::<_, String>(0)
        })?;
        let mut events = Vec::new();
        // Leave room for the response envelope and cursor. Do not load a whole page first.
        let mut bytes = 1024usize;
        for row in rows {
            let json = row?;
            if bytes + json.len() + 1 > MAX_BATCH_BYTES {
                if events.is_empty() {
                    return Err(DomainError::PayloadTooLarge.into());
                }
                break;
            }
            bytes += json.len() + 1;
            events.push(serde_json::from_str(&json)?);
        }
        Ok(events)
    }

    pub fn append(&mut self, event: &SessionEvent) -> Result<(), StoreError> {
        self.append_batch(std::slice::from_ref(event))?;
        Ok(())
    }

    pub fn append_batch(
        &mut self,
        events: &[SessionEvent],
    ) -> Result<Vec<CommittedEvent>, StoreError> {
        if events.is_empty() || events.len() > MAX_BATCH_EVENTS {
            return Err(StoreError::InvalidLimit);
        }
        self.append_prepared(EventBatch::new(events.to_vec())?)
    }

    pub fn append_prepared(
        &mut self,
        batch: EventBatch,
    ) -> Result<Vec<CommittedEvent>, StoreError> {
        let transaction = self.connection.transaction()?;
        let mut session = read_session(&transaction, &batch.records[0].event.session_id)?;
        let mut committed = Vec::new();
        for record in batch.records {
            if session.apply(&record.event)? == rove_core::ApplyResult::Applied {
                persist_event(&transaction, &session, &record.event, &record.json)?;
                committed.push(record);
            }
        }
        if let Some(last) = committed.last() {
            persist_projection(&transaction, &session, last.event.recorded_at_ms)?;
        }
        transaction.commit()?;
        Ok(committed)
    }

    pub fn queue_decision(
        &mut self,
        id: &str,
        command: &DecisionCommand,
        now_ms: i64,
    ) -> Result<DecisionReceipt, StoreError> {
        Ok(self.queue_decision_committed(id, command, now_ms)?.0)
    }

    pub fn queue_decision_committed(
        &mut self,
        id: &str,
        command: &DecisionCommand,
        now_ms: i64,
    ) -> Result<(DecisionReceipt, Option<CommittedEvent>), StoreError> {
        let transaction = self.connection.transaction()?;
        let body = serde_json::to_string(command)?;
        let existing: Option<(String, String)> = transaction
            .query_row(
                "SELECT payload, receipt FROM commands WHERE session_id=?1 AND command_id=?2",
                params![id, command.command_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        if let Some((payload, receipt)) = existing {
            if payload != body {
                return Err(StoreError::CommandConflict);
            }
            return Ok((serde_json::from_str(&receipt)?, None));
        }
        let mut session = read_session(&transaction, id)?;
        session.validate_decision(command, now_ms)?;
        let event = SessionEvent {
            sequence: session.last_seq + 1,
            session_id: id.to_owned(),
            runtime_epoch: session.runtime_epoch.clone(),
            recorded_at_ms: now_ms,
            payload: EventPayload::DecisionQueued {
                request_id: command.request_id.clone(),
                decision: command.decision.clone(),
            },
        };
        session.apply(&event)?;
        let json = encode_event(&event)?;
        persist_event(&transaction, &session, &event, &json)?;
        persist_projection(&transaction, &session, now_ms)?;
        let receipt = DecisionReceipt {
            command_id: command.command_id.clone(),
            request_id: command.request_id.clone(),
            sequence: event.sequence,
            status: "queued".to_owned(),
        };
        transaction.execute(
            "INSERT INTO commands(session_id, command_id, payload, receipt, accepted_at_ms) VALUES (?1, ?2, ?3, ?4, ?5)",
            params![id, command.command_id, body, serde_json::to_string(&receipt)?, now_ms],
        )?;
        transaction.execute("UPDATE notification_outbox SET state='superseded' WHERE session_id=?1 AND state='pending' AND kind='request_attention'", [id])?;
        transaction.commit()?;
        Ok((receipt, Some(CommittedEvent { event, json })))
    }

    pub fn pending_notifications(&self) -> Result<u64, StoreError> {
        Ok(self.connection.query_row(
            "SELECT COUNT(*) FROM notification_outbox WHERE state='pending'",
            [],
            |row| row.get(0),
        )?)
    }

    pub fn event_query_plan(&self) -> Result<Vec<String>, StoreError> {
        let mut query = self.connection.prepare("EXPLAIN QUERY PLAN SELECT payload FROM events WHERE session_id=?1 AND sequence>?2 ORDER BY sequence LIMIT ?3")?;
        let rows = query.query_map(params!["session-demo", 0i64, 100i64], |row| row.get(3))?;
        rows.map(|row| row.map_err(StoreError::from)).collect()
    }
}

fn read_session(connection: &Connection, id: &str) -> Result<Session, StoreError> {
    let json: Option<String> = connection
        .query_row(
            "SELECT projection FROM sessions WHERE session_id=?1",
            [id],
            |row| row.get(0),
        )
        .optional()?;
    Ok(serde_json::from_str(&json.ok_or(StoreError::NotFound)?)?)
}

fn sql_sequence(value: u64) -> Result<i64, StoreError> {
    i64::try_from(value).map_err(|_| StoreError::SequenceOverflow)
}

fn encode_event(event: &SessionEvent) -> Result<String, StoreError> {
    struct LimitedBuffer(Vec<u8>);
    impl std::io::Write for LimitedBuffer {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            if bytes.len() > MAX_EVENT_BYTES - self.0.len() {
                return Err(std::io::Error::from(std::io::ErrorKind::FileTooLarge));
            }
            self.0.extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let mut buffer = LimitedBuffer(Vec::new());
    serde_json::to_writer(&mut buffer, event).map_err(|error| {
        if error.is_io() {
            StoreError::Domain(DomainError::PayloadTooLarge)
        } else {
            StoreError::Json(error)
        }
    })?;
    // serde_json only emits UTF-8. Keep conversion checked rather than using unsafe.
    String::from_utf8(buffer.0).map_err(|_| DomainError::InvalidTransition.into())
}

fn persist_projection(
    transaction: &Transaction<'_>,
    session: &Session,
    now_ms: i64,
) -> Result<(), StoreError> {
    transaction.execute("UPDATE sessions SET last_seq=?2, updated_at_ms=?3, projection=?4, phase=?5, has_pending=?6 WHERE session_id=?1", params![session.id, sql_sequence(session.last_seq)?, now_ms, serde_json::to_string(session)?, serde_json::to_string(&session.phase)?, session.pending.is_some()])?;
    Ok(())
}

fn persist_event(
    transaction: &Transaction<'_>,
    session: &Session,
    event: &SessionEvent,
    json: &str,
) -> Result<(), StoreError> {
    if matches!(
        event.payload,
        EventPayload::RequestResolved { .. } | EventPayload::TurnFinished { .. }
    ) {
        transaction.execute("UPDATE notification_outbox SET state='superseded' WHERE session_id=?1 AND state='pending' AND kind='request_attention'", [&session.id])?;
    }
    transaction.execute(
        "INSERT INTO events(session_id, sequence, recorded_at_ms, payload) VALUES (?1, ?2, ?3, ?4)",
        params![
            session.id,
            sql_sequence(event.sequence)?,
            event.recorded_at_ms,
            json
        ],
    )?;
    let kind = match event.payload {
        EventPayload::RequestOpened { .. } => Some("request_attention"),
        EventPayload::TurnFinished { .. } => Some("turn_finished"),
        _ => None,
    };
    if let Some(kind) = kind {
        transaction.execute("INSERT INTO notification_outbox(session_id, event_sequence, kind, next_attempt_ms) VALUES (?1, ?2, ?3, ?4)", params![session.id, sql_sequence(event.sequence)?, kind, event.recorded_at_ms])?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use rove_core::{Decision, Delivery, demo_request, demo_session};

    fn seed(store: &mut Store) -> Session {
        let session = demo_session();
        store.create_session(&session, 0).unwrap();
        store
            .append(&SessionEvent {
                sequence: 1,
                session_id: session.id.clone(),
                runtime_epoch: session.runtime_epoch.clone(),
                recorded_at_ms: 0,
                payload: EventPayload::RequestOpened {
                    request: demo_request(0),
                },
            })
            .unwrap();
        session
    }
    fn command(id: &str) -> DecisionCommand {
        DecisionCommand {
            command_id: id.into(),
            runtime_epoch: "runtime-demo-1".into(),
            request_id: "approval-demo-1".into(),
            revision: 1,
            decision: Decision::Approve,
        }
    }

    #[test]
    fn v1_migration_preserves_foundation_and_managed_journal_survives_reopen() {
        use rove_core::workbench::{TaskView, WorkReceipt, Workspace};
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("upgrade.db");
        let connection = Connection::open(&path).unwrap();
        connection
            .execute_batch(include_str!("../migrations/001_initial.sql"))
            .unwrap();
        let mut legacy = Store { connection };
        seed(&mut legacy);
        drop(legacy);
        let mut store = Store::open(&path).unwrap();
        assert_eq!(store.session("session-demo").unwrap().last_seq, 1);
        assert_eq!(
            store
                .connection
                .pragma_query_value::<i64, _>(None, "user_version", |row| row.get(0))
                .unwrap(),
            10
        );
        let task = TaskView {
            subagent: None,
            history_generation: String::new(),
            id: "native-thread".into(),
            runtime_epoch: "epoch".into(),
            title: "Test".into(),
            workspace: Workspace {
                id: "playground".into(),
                name: "Test".into(),
                path: "/tmp".into(),
            },
            model: "fixture".into(),
            status: "running".into(),
            turn_id: Some("turn".into()),
            items: vec![],
            requests: vec![],
            error: None,
            updated_at_ms: 1,
            cursor: 12,
            trimmed: false,
            origin: "rove".into(),
            history_cursor: None,
            collaboration_mode: None,
            effort: None,
            service_tier: None,
            token_usage: None,
            goal: None,
        };
        store.save_managed_task(&task).unwrap();
        let mut receipt = WorkReceipt {
            command_id: "stable-id".into(),
            task_id: Some(task.id),
            status: "dispatching".into(),
            message: None,
        };
        store
            .accept_managed_command("epoch", "canonical-payload", &receipt, 1)
            .unwrap();
        assert!(
            store
                .accept_managed_command("epoch", "different-payload", &receipt, 2)
                .is_err()
        );
        drop(store);
        let mut reopened = Store::open(&path).unwrap();
        let (payload, saved) = reopened.managed_command("stable-id").unwrap().unwrap();
        assert_eq!(payload, "canonical-payload");
        assert_eq!(saved.status, "dispatching");
        assert_eq!(reopened.managed_tasks().unwrap()[0].cursor, 12);
        receipt.status = "native_accepted".into();
        reopened.finish_managed_command(&receipt).unwrap();
        drop(reopened);
        assert_eq!(
            Store::open(&path)
                .unwrap()
                .managed_command("stable-id")
                .unwrap()
                .unwrap()
                .1
                .status,
            "native_accepted"
        );
    }

    #[test]
    fn approval_receipt_is_idempotent_and_competing_decisions_conflict() {
        let mut store = Store::open(":memory:").unwrap();
        let session = seed(&mut store);
        assert_eq!(store.pending_notifications().unwrap(), 1);
        let receipt = store
            .queue_decision(&session.id, &command("c1"), 5)
            .unwrap();
        assert_eq!(
            store
                .queue_decision(&session.id, &command("c1"), 4_000_000)
                .unwrap(),
            receipt
        );
        assert!(matches!(
            store.queue_decision(&session.id, &command("c2"), 6),
            Err(StoreError::Domain(DomainError::AlreadyDecided))
        ));
        let mut changed = command("c1");
        changed.decision = Decision::Reject;
        assert!(matches!(
            store.queue_decision(&session.id, &changed, 6),
            Err(StoreError::CommandConflict)
        ));
        assert_eq!(
            store
                .session(&session.id)
                .unwrap()
                .pending
                .unwrap()
                .delivery,
            Delivery::Queued
        );
        assert_eq!(store.events(&session.id, 0, 100).unwrap().len(), 2);
        assert_eq!(store.pending_notifications().unwrap(), 0);
    }

    #[test]
    fn reopen_preserves_projection_receipt_and_incremental_query() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rove.db");
        {
            let mut store = Store::open(&path).unwrap();
            let session = seed(&mut store);
            store
                .queue_decision(&session.id, &command("c1"), 5)
                .unwrap();
        }
        let mut reopened = Store::open(&path).unwrap();
        assert_eq!(reopened.session("session-demo").unwrap().last_seq, 2);
        assert_eq!(
            reopened
                .queue_decision("session-demo", &command("c1"), 10)
                .unwrap()
                .status,
            "queued"
        );
        assert_eq!(
            reopened.events("session-demo", 1, 100).unwrap()[0].sequence,
            2
        );
    }

    #[test]
    fn rejected_decision_does_not_write_event_or_suppress_notification() {
        let mut store = Store::open(":memory:").unwrap();
        seed(&mut store);
        let mut invalid = command("stale");
        invalid.runtime_epoch = "other".into();
        assert!(store.queue_decision("session-demo", &invalid, 10).is_err());
        assert_eq!(store.events("session-demo", 0, 100).unwrap().len(), 1);
        assert_eq!(store.pending_notifications().unwrap(), 1);
        assert!(matches!(
            store.events("missing", 0, 1),
            Err(StoreError::NotFound)
        ));
        assert!(matches!(
            store.events("session-demo", 0, 0),
            Err(StoreError::InvalidLimit)
        ));
    }

    #[test]
    fn native_resolution_supersedes_old_attention_atomically() {
        let mut store = Store::open(":memory:").unwrap();
        let session = seed(&mut store);
        store
            .append(&SessionEvent {
                sequence: 2,
                session_id: session.id.clone(),
                runtime_epoch: session.runtime_epoch.clone(),
                recorded_at_ms: 20,
                payload: EventPayload::RequestResolved {
                    request_id: "approval-demo-1".into(),
                },
            })
            .unwrap();
        assert_eq!(store.pending_notifications().unwrap(), 0);
        assert!(store.session(&session.id).unwrap().pending.is_none());
        assert!(matches!(
            store.queue_decision(&session.id, &command("late"), 21),
            Err(StoreError::Domain(DomainError::RequestNotPending))
        ));
    }

    #[test]
    fn cursor_query_uses_primary_key_range() {
        let store = Store::open(":memory:").unwrap();
        let plan = store.event_query_plan().unwrap();
        println!("event query plan: {plan:?}");
        assert!(
            plan.iter()
                .any(|line| line.contains("SEARCH events USING PRIMARY KEY")
                    && line.contains("sequence>"))
        );
        assert!(!plan.iter().any(|line| line.contains("SCAN events")));
    }

    fn output(sequence: u64, text: &str) -> SessionEvent {
        SessionEvent {
            sequence,
            session_id: "session-demo".into(),
            runtime_epoch: "runtime-demo-1".into(),
            recorded_at_ms: 10,
            payload: EventPayload::OutputDelta { text: text.into() },
        }
    }

    #[test]
    fn failed_batch_rolls_back_events_projection_and_notification_intent() {
        let mut store = Store::open(":memory:").unwrap();
        let session = seed(&mut store);
        let before = store.session(&session.id).unwrap();
        let events = [
            SessionEvent {
                payload: EventPayload::RequestResolved {
                    request_id: "approval-demo-1".into(),
                },
                ..output(2, "")
            },
            output(4, "gap"),
        ];
        assert!(matches!(
            store.append_batch(&events),
            Err(StoreError::Domain(DomainError::Gap { .. }))
        ));
        assert_eq!(store.session(&session.id).unwrap(), before);
        assert_eq!(store.events(&session.id, 0, 200).unwrap().len(), 1);
        assert_eq!(store.pending_notifications().unwrap(), 1);
        let committed = store
            .append_batch(&[output(2, "valid"), output(3, " batch")])
            .unwrap();
        assert_eq!(committed.len(), 2);
        assert_eq!(
            store.session(&session.id).unwrap().output.text(),
            "valid batch"
        );
        assert!(
            store
                .append_batch(&[output(2, "valid"), output(3, " batch")])
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn batch_limits_apply_to_encoded_bytes_and_reject_without_writes() {
        let mut store = Store::open(":memory:").unwrap();
        seed(&mut store);
        let too_many = (2..=66).map(|seq| output(seq, "a")).collect::<Vec<_>>();
        assert!(matches!(
            store.append_batch(&too_many),
            Err(StoreError::InvalidLimit)
        ));
        let too_large = (2..=33)
            .map(|seq| output(seq, &"x".repeat(8192)))
            .collect::<Vec<_>>();
        assert!(matches!(
            store.append_batch(&too_large),
            Err(StoreError::Domain(DomainError::PayloadTooLarge))
        ));
        // JSON escaping, rather than raw UTF-8 length, determines the transport budget.
        assert!(matches!(
            store.append(&output(2, &"\0".repeat(4000))),
            Err(StoreError::Domain(DomainError::PayloadTooLarge))
        ));
        assert_eq!(store.session("session-demo").unwrap().last_seq, 1);
    }

    #[test]
    fn byte_limited_pages_remain_contiguous_and_fit_the_wire_envelope() {
        let directory = tempfile::tempdir().unwrap();
        let mut store = Store::open(directory.path().join("pages.db")).unwrap();
        seed(&mut store);
        for start in [2, 26, 50] {
            let events = (start..start + 24)
                .map(|seq| output(seq, &"x".repeat(8192)))
                .collect::<Vec<_>>();
            store.append_batch(&events).unwrap();
        }
        let mut cursor = 1;
        let mut pages = 0;
        while cursor < 73 {
            let items = store.events("session-demo", cursor, 200).unwrap();
            assert!(!items.is_empty());
            assert_eq!(items[0].sequence, cursor + 1);
            for pair in items.windows(2) {
                assert_eq!(pair[1].sequence, pair[0].sequence + 1);
            }
            cursor = items.last().unwrap().sequence;
            let response = serde_json::json!({ "items": items, "next_cursor": cursor.to_string() });
            assert!(serde_json::to_vec(&response).unwrap().len() <= MAX_BATCH_BYTES);
            pages += 1;
        }
        assert!(pages > 1);
        assert_eq!(cursor, 73);
    }
}
