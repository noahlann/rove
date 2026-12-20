use super::{Store, StoreError};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

const NOTICE_PAGE_SQL: &str = "SELECT id,task_id,runtime_epoch,kind,status,created_at_ms,read_at_ms,result_title,summary,provider,workspace_name FROM workbench_notifications WHERE created_at_ms<?1 UNION ALL SELECT id,task_id,runtime_epoch,kind,status,created_at_ms,read_at_ms,result_title,summary,provider,workspace_name FROM workbench_notifications WHERE created_at_ms=?1 AND id>?2 ORDER BY created_at_ms DESC,id LIMIT 64";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub scope: String,
    pub created_at_ms: i64,
    pub revoked_at_ms: Option<i64>,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "scope", rename_all = "snake_case", deny_unknown_fields)]
pub enum NoticeCleanup {
    One { id: String },
    Read { through_ms: i64 },
    All { through_ms: i64 },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WebNotification {
    pub id: String,
    pub task_id: String,
    pub runtime_epoch: String,
    pub kind: String,
    pub status: String,
    pub created_at_ms: i64,
    pub read_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub route: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_id: Option<String>,
}

impl Store {
    pub fn setting(&self, key: &str) -> Result<Option<String>, StoreError> {
        Ok(self
            .connection
            .query_row(
                "SELECT value FROM app_settings WHERE key=?1",
                [key],
                |row| row.get(0),
            )
            .optional()?)
    }

    pub fn save_setting(&mut self, key: &str, value: &str) -> Result<(), StoreError> {
        if key.len() > 64 || value.len() > 32 * 1024 {
            return Err(StoreError::InvalidLimit);
        }
        self.connection.execute("INSERT INTO app_settings(key,value) VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", params![key,value])?;
        Ok(())
    }

    pub fn create_ticket(
        &mut self,
        hash: &str,
        scope: &str,
        expires: i64,
        now: i64,
    ) -> Result<(), StoreError> {
        let transaction = self.connection.transaction()?;
        transaction.execute("DELETE FROM device_tickets WHERE hash IN (SELECT hash FROM device_tickets WHERE expires_at_ms<=?1 OR consumed_at_ms IS NOT NULL LIMIT 128)", [now])?;
        let count: i64 =
            transaction.query_row("SELECT count(*) FROM device_tickets", [], |row| row.get(0))?;
        if count >= 32 {
            return Err(StoreError::InvalidLimit);
        }
        transaction.execute(
            "INSERT INTO device_tickets(hash,scope,expires_at_ms) VALUES (?1,?2,?3)",
            params![hash, scope, expires],
        )?;
        transaction.commit()?;
        Ok(())
    }

    pub fn exchange_ticket(
        &mut self,
        hash: &str,
        token_hash: &str,
        id: &str,
        name: &str,
        now: i64,
    ) -> Result<Device, StoreError> {
        self.exchange_scoped_ticket(hash, token_hash, id, name, now, None)
    }

    pub fn exchange_scoped_ticket(
        &mut self,
        hash: &str,
        token_hash: &str,
        id: &str,
        name: &str,
        now: i64,
        expected_scope: Option<&str>,
    ) -> Result<Device, StoreError> {
        let transaction = self.connection.transaction()?;
        let scope: Option<String> = transaction.query_row("SELECT scope FROM device_tickets WHERE hash=?1 AND consumed_at_ms IS NULL AND expires_at_ms>?2", params![hash,now], |row| row.get(0)).optional()?;
        let scope = scope
            .filter(|actual| expected_scope.is_none_or(|expected| actual == expected))
            .ok_or(StoreError::NotFound)?;
        transaction.execute(
            "UPDATE device_tickets SET consumed_at_ms=?2 WHERE hash=?1",
            params![hash, now],
        )?;
        transaction.execute(
            "INSERT INTO devices(id,name,token_hash,scope,created_at_ms) VALUES (?1,?2,?3,?4,?5)",
            params![id, name, token_hash, scope, now],
        )?;
        transaction.commit()?;
        Ok(Device {
            id: id.into(),
            name: name.into(),
            scope,
            created_at_ms: now,
            revoked_at_ms: None,
        })
    }

    pub fn device_for_token(&self, hash: &str) -> Result<Option<Device>, StoreError> {
        Ok(self.connection.query_row("SELECT id,name,scope,created_at_ms,revoked_at_ms FROM devices WHERE token_hash=?1 AND revoked_at_ms IS NULL", [hash], device).optional()?)
    }
    pub fn device_active(&self, id: &str) -> Result<bool, StoreError> {
        Ok(self
            .connection
            .query_row(
                "SELECT revoked_at_ms IS NULL FROM devices WHERE id=?1",
                [id],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or(false))
    }

    pub fn devices(
        &self,
        cursor: Option<&str>,
    ) -> Result<(Vec<Device>, Option<String>), StoreError> {
        // Pairings are append-only. Resolve an opaque device ID to its indexed insertion order.
        let mut query = self.connection.prepare(
            "SELECT id,name,scope,created_at_ms,revoked_at_ms FROM devices
             WHERE rowid < CASE WHEN ?1 IS NULL THEN 9223372036854775807
               ELSE (SELECT rowid FROM devices WHERE id=?1) END
             ORDER BY rowid DESC LIMIT 129",
        )?;
        let mut items = query
            .query_map([cursor], device)?
            .collect::<Result<Vec<_>, _>>()?;
        let next = (items.len() > 128).then(|| items[127].id.clone());
        items.truncate(128);
        Ok((items, next))
    }

    pub fn revoke_device(&mut self, id: &str, now: i64) -> Result<(), StoreError> {
        if self.connection.execute(
            "UPDATE devices SET revoked_at_ms=COALESCE(revoked_at_ms,?2) WHERE id=?1",
            params![id, now],
        )? == 0
        {
            return Err(StoreError::NotFound);
        }
        Ok(())
    }

    pub fn notification(&self, id: &str) -> Result<WebNotification, StoreError> {
        current_notice(&self.connection, id)
    }

    pub fn notifications(
        &self,
        before: i64,
        after_id: &str,
    ) -> Result<Vec<WebNotification>, StoreError> {
        let mut query = self.connection.prepare(NOTICE_PAGE_SQL)?;
        Ok(query
            .query_map(params![before, after_id], notification)?
            .collect::<Result<Vec<_>, _>>()?)
    }

    pub fn read_notification(&mut self, id: &str, now: i64) -> Result<(), StoreError> {
        if self.connection.execute(
            "UPDATE workbench_notifications SET read_at_ms=COALESCE(read_at_ms,?2) WHERE id=?1",
            params![id, now],
        )? == 0
        {
            return Err(StoreError::NotFound);
        }
        Ok(())
    }
    pub fn read_session_results(
        &mut self,
        task: &str,
        epoch: &str,
        through: i64,
        now: i64,
    ) -> Result<usize, StoreError> {
        Ok(self
            .connection
            .execute(READ_SESSION_SQL, params![task, epoch, through, now])?)
    }

    pub fn read_all_notifications(&mut self, now: i64) -> Result<usize, StoreError> {
        Ok(self.connection.execute(
            "UPDATE workbench_notifications SET read_at_ms=?1 WHERE read_at_ms IS NULL",
            [now],
        )?)
    }

    pub fn unread_notifications(&self) -> Result<i64, StoreError> {
        Ok(self.connection.query_row(
            "SELECT count(*) FROM workbench_notifications WHERE read_at_ms IS NULL",
            [],
            |row| row.get(0),
        )?)
    }

    pub fn clear_notifications(&mut self, scope: NoticeCleanup) -> Result<usize, StoreError> {
        // An informational Hook can stay open indefinitely without a pending decision.
        const HISTORY: &str = "(status <> 'open' OR kind = 'hook_notification')";
        let tx = self.connection.transaction()?;
        let (predicate, value): (&str, &dyn rusqlite::ToSql) = match &scope {
            NoticeCleanup::One { id } => ("id = ?1", id),
            NoticeCleanup::Read { through_ms } => {
                ("created_at_ms <= ?1 AND read_at_ms IS NOT NULL", through_ms)
            }
            NoticeCleanup::All { through_ms } => ("created_at_ms <= ?1", through_ms),
        };
        let filter = format!("{predicate} AND {HISTORY}");
        // Keep the short-lived delivery IDs for Hook deduplication, not their pending work.
        tx.execute(
            &format!(
                "UPDATE notification_deliveries SET state='obsolete' WHERE state='pending'
             AND id IN (SELECT id FROM workbench_notifications WHERE {filter})"
            ),
            [value],
        )?;
        let count = tx.execute(
            &format!("DELETE FROM workbench_notifications WHERE {filter}"),
            [value],
        )?;
        tx.commit()?;
        Ok(count)
    }

    // Low-frequency control/turn effects share one commit with the bounded projection.
    pub fn save_workbench_effect(
        &mut self,
        task: &rove_core::workbench::TaskView,
        notice: &WebNotification,
    ) -> Result<WebNotification, StoreError> {
        self.save_workbench_result(task, notice, None)
    }
    pub fn save_workbench_result(
        &mut self,
        task: &rove_core::workbench::TaskView,
        notice: &WebNotification,
        answer: Option<(&str, bool)>,
    ) -> Result<WebNotification, StoreError> {
        let snapshot = serde_json::to_string(task)?;
        if snapshot.len() > 2 * 1024 * 1024 || notice.id.len() > 1024 {
            return Err(StoreError::InvalidLimit);
        }
        let transaction = self.connection.transaction()?;
        transaction.execute("INSERT INTO managed_tasks(task_id,updated_at_ms,snapshot) VALUES (?1,?2,?3) ON CONFLICT(task_id) DO UPDATE SET updated_at_ms=excluded.updated_at_ms,snapshot=excluded.snapshot",params![task.id,task.updated_at_ms,snapshot])?;
        transaction.execute("INSERT INTO workbench_notifications(id,task_id,runtime_epoch,kind,status,created_at_ms,provider,workspace_name,result_title) VALUES (?1,?2,?3,?4,?5,?6,'codex',?7,?8) ON CONFLICT(id) DO UPDATE SET status=excluded.status,runtime_epoch=excluded.runtime_epoch", params![notice.id,notice.task_id,notice.runtime_epoch,notice.kind,notice.status,notice.created_at_ms,task.workspace.name.chars().take(48).collect::<String>(),task.title.chars().take(60).collect::<String>()])?;
        if notice.kind == "completed"
            && let Some((text, truncated)) = answer
        {
            let inserted = transaction.execute(
                "INSERT INTO notice_answers(id,answer,truncated) VALUES (?1,?2,?3) ON CONFLICT(id) DO NOTHING",
                params![notice.id,text,truncated])?;
            if inserted == 1 {
                let plain = text
                    .trim()
                    .trim_start_matches("[P]")
                    .trim()
                    .trim_start_matches(['#', '>', ' ', '-'])
                    .replace(['*', '`'], "");
                let mut summary = plain.split_whitespace().collect::<Vec<_>>().join(" ");
                if let Some((offset, _)) = summary.char_indices().nth(108) {
                    summary.truncate(offset);
                    summary.push('…');
                }
                transaction.execute(
                    "UPDATE workbench_notifications SET summary=?2 WHERE id=?1",
                    params![notice.id, summary],
                )?;
            }
        }
        if notice.kind == "failed"
            && let Some(reason) = &task.error
        {
            // Diagnostics are only available from authenticated detail, never a push preview.
            let end = reason.floor_char_boundary(256 * 1024);
            transaction.execute(
                "INSERT INTO notice_answers(id,answer,truncated) VALUES (?1,?2,?3) ON CONFLICT(id) DO NOTHING",
                params![notice.id, &reason[..end], end < reason.len()])?;
        }
        if kind_is_terminal(&notice.kind) {
            transaction.execute("UPDATE workbench_notifications SET status='obsolete' WHERE task_id=?1 AND kind='attention' AND status='open'",[&task.id])?;
        }
        if notice.status == "open"
            || matches!(
                notice.status.as_str(),
                "completed" | "failed" | "interrupted"
            )
        {
            transaction.execute("INSERT INTO notification_deliveries(id,next_attempt_ms,expires_at_ms,updated_at_ms) VALUES (?1,?2,?3,?2) ON CONFLICT(id) DO NOTHING", params![notice.id,notice.created_at_ms,notice.created_at_ms.saturating_add(600_000)])?;
            let request = task.requests.iter().find(|r| {
                notice.kind == "attention" && notice.id.ends_with(&format!(":attention:{}", r.id))
            });
            transaction.execute("UPDATE notice_routes SET history_generation=?2,request_id=?3,turn_id=?4 WHERE id=?1 AND history_generation IS NULL",
                params![notice.id,task.history_generation,request.map(|r| &r.id),request.map(|r| &r.turn_id).or(task.turn_id.as_ref())])?;
        }
        transaction.execute("DELETE FROM workbench_notifications WHERE id IN (SELECT id FROM workbench_notifications WHERE status<>'open' ORDER BY created_at_ms DESC,id LIMIT 64 OFFSET 256)", [])?;
        let saved = current_notice(&transaction, &notice.id)?;
        transaction.commit()?;
        Ok(saved)
    }
}

const READ_SESSION_SQL: &str = "UPDATE workbench_notifications SET read_at_ms=?4
      WHERE task_id=?1 AND runtime_epoch=?2 AND created_at_ms<=?3 AND read_at_ms IS NULL
        AND ((kind IN ('completed','failed','interrupted') AND status=kind)
          OR (kind='attention' AND status IN ('obsolete','resolved')))";

fn kind_is_terminal(kind: &str) -> bool {
    matches!(kind, "completed" | "failed" | "interrupted")
}

fn device(row: &rusqlite::Row<'_>) -> rusqlite::Result<Device> {
    Ok(Device {
        id: row.get(0)?,
        name: row.get(1)?,
        scope: row.get(2)?,
        created_at_ms: row.get(3)?,
        revoked_at_ms: row.get(4)?,
    })
}
pub(crate) fn current_notice(
    db: &rusqlite::Connection,
    id: &str,
) -> Result<WebNotification, StoreError> {
    db.query_row(
        "SELECT n.id,n.task_id,n.runtime_epoch,n.kind,n.status,n.created_at_ms,n.read_at_ms,n.result_title,n.summary,n.provider,n.workspace_name,r.route
        FROM workbench_notifications n LEFT JOIN notice_routes r ON n.id=r.id WHERE n.id=?1",
        [id],
        |row| {
            let mut notice = notification(row)?;
            notice.route = row.get(11)?;
            Ok(notice)
        },
    )
    .optional()?
    .ok_or(StoreError::NotFound)
}
fn notification(row: &rusqlite::Row<'_>) -> rusqlite::Result<WebNotification> {
    Ok(WebNotification {
        id: row.get(0)?,
        task_id: row.get(1)?,
        runtime_epoch: row.get(2)?,
        kind: row.get(3)?,
        status: row.get(4)?,
        created_at_ms: row.get(5)?,
        read_at_ms: row.get(6)?,
        result_title: row.get(7)?,
        summary: row.get(8)?,
        provider: row.get(9)?,
        workspace_name: row.get(10)?,
        terminal_id: None,
        route: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use rove_core::workbench::{TaskView, Workspace};

    fn task() -> TaskView {
        TaskView {
            subagent: None,
            history_generation: String::new(),
            id: "task".into(),
            runtime_epoch: "epoch".into(),
            title: "Test".into(),
            workspace: Workspace {
                id: "test".into(),
                name: "Test".into(),
                path: "/tmp".into(),
            },
            model: String::new(),
            status: "idle".into(),
            turn_id: None,
            items: vec![],
            requests: vec![],
            error: None,
            updated_at_ms: 1,
            cursor: 0,
            trimmed: false,
            origin: "rove".into(),
            history_cursor: None,
            collaboration_mode: None,
            effort: None,
            service_tier: None,
            token_usage: None,
            goal: None,
        }
    }
    fn notice(id: &str, kind: &str) -> WebNotification {
        WebNotification {
            id: id.into(),
            task_id: "task".into(),
            runtime_epoch: "epoch".into(),
            kind: kind.into(),
            status: "open".into(),
            created_at_ms: 10,
            read_at_ms: None,
            route: None,
            result_title: None,
            summary: None,
            provider: None,
            workspace_name: None,
            terminal_id: None,
        }
    }

    #[test]
    fn push_waits_for_reads_and_rechecks_current_device_preview() {
        let mut s = Store::open(":memory:").unwrap();
        s.save_setting("machine_id", "machine").unwrap();
        s.create_ticket("ticket", "read", 100, 1).unwrap();
        s.exchange_ticket("ticket", "token", "device", "phone", 2)
            .unwrap();
        s.set_push("device", Some(("a", b"sealed")), None).unwrap();
        assert!(!s.push_preview("device").unwrap());
        let mut n = notice("first", "completed");
        n.status = "completed".into();
        let saved = s
            .save_workbench_result(&task(), &n, Some(("First", false)))
            .unwrap();
        assert_eq!(saved.workspace_name, Some(task().workspace.name));
        assert_eq!(saved.provider.as_deref(), Some("codex"));
        assert_eq!(saved.summary.as_deref(), Some("First"));
        assert!(s.claim_push(2009).unwrap().is_none());
        s.read_notification("first", 100).unwrap();
        assert!(s.claim_push(2010).unwrap().is_none());
        n.id = "second".into();
        s.save_workbench_result(&task(), &n, Some(("Second", false)))
            .unwrap();
        s.set_push("device", Some(("a", b"sealed")), Some(true))
            .unwrap();
        let job = s.claim_push(2010).unwrap().unwrap();
        assert!(job.preview);
        assert_eq!(job.summary.as_deref(), Some("Second"));
        s.set_push("device", Some(("a", b"sealed")), Some(false))
            .unwrap();
        let retry = s.claim_push(17010).unwrap().unwrap();
        assert!(retry.summary.is_none() && !retry.preview);
    }

    #[test]
    fn pairing_pages_and_fanout_survive_revocation_across_page_boundaries() {
        let mut store = Store::open(":memory:").unwrap();
        for i in 0..137 {
            let id = format!("phone-{i}");
            store.create_ticket(&id, "control", 3000, 0).unwrap();
            store.exchange_ticket(&id, &id, &id, &id, 1).unwrap();
            store
                .set_push(&id, Some((&id, b"encrypted")), None)
                .unwrap();
        }
        let (first, cursor) = store.devices(None).unwrap();
        assert_eq!(first.len(), 128);
        assert_eq!(first[0].id, "phone-136");
        let (second, end) = store.devices(cursor.as_deref()).unwrap();
        assert_eq!(second.len(), 9);
        assert!(end.is_none());
        assert_eq!(second.last().unwrap().id, "phone-0");
        store.revoke_device("phone-0", 2).unwrap();
        assert!(store.device_for_token("phone-0").unwrap().is_none());
        assert!(store.device_for_token("phone-1").unwrap().is_some());
        store.native_prompt("prompt", 3, 1000, "open").unwrap();
        let queued: i64 = store
            .connection
            .query_row(
                "SELECT count(*) FROM push_jobs WHERE id='prompt'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(queued, 136);
    }

    #[test]
    fn pairing_is_single_use_expires_and_revocation_survives_reopen() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("pair.db");
        let mut store = Store::open(&path).unwrap();
        store.create_ticket("ticket", "read", 100, 1).unwrap();
        store
            .exchange_ticket("ticket", "token", "device", "Browser", 2)
            .unwrap();
        assert!(matches!(
            store.exchange_ticket("ticket", "other", "duplicate", "Other", 3),
            Err(StoreError::NotFound)
        ));
        store.create_ticket("expired", "control", 5, 3).unwrap();
        assert!(matches!(
            store.exchange_ticket("expired", "other", "expired-device", "Other", 5),
            Err(StoreError::NotFound)
        ));
        assert_eq!(
            store.device_for_token("token").unwrap().unwrap().scope,
            "read"
        );
        store.revoke_device("device", 6).unwrap();
        drop(store);
        let store = Store::open(path).unwrap();
        assert!(store.device_for_token("token").unwrap().is_none());
        assert!(!store.device_active("device").unwrap());
        assert_eq!(store.devices(None).unwrap().0[0].revoked_at_ms, Some(6));
    }

    #[test]
    fn cleanup_removes_saved_results_routes_and_jobs_but_preserves_actions_and_newer_notices() {
        let mut s = Store::open(":memory:").unwrap();
        s.create_ticket("ticket", "read", 100, 1).unwrap();
        s.exchange_ticket("ticket", "token", "device", "phone", 2)
            .unwrap();
        s.set_push("device", Some(("a", b"sealed")), None).unwrap();
        let mut n = notice("done", "completed");
        n.status = "completed".into();
        let saved = s
            .save_workbench_result(&task(), &n, Some(("answer", false)))
            .unwrap();
        s.read_notification("done", 11).unwrap();
        n.id = "unread".into();
        s.save_workbench_effect(&task(), &n).unwrap();
        n.id = "new".into();
        n.created_at_ms = 20;
        s.save_workbench_effect(&task(), &n).unwrap();
        s.native_prompt("permission", 10, 60, "open").unwrap();
        s.read_notification("permission", 11).unwrap();
        assert_eq!(
            s.clear_notifications(NoticeCleanup::One {
                id: "permission".into()
            })
            .unwrap(),
            0
        );
        assert_eq!(
            s.clear_notifications(NoticeCleanup::Read { through_ms: 15 })
                .unwrap(),
            1
        );
        assert!(matches!(
            s.notice_detail(saved.route.as_ref().unwrap(), true),
            Err(StoreError::NotFound)
        ));
        assert_eq!(
            s.connection
                .query_row("SELECT count(*) FROM notice_answers", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            s.connection
                .query_row("SELECT count(*) FROM push_jobs WHERE id='done'", [], |r| {
                    r.get::<_, i64>(0)
                })
                .unwrap(),
            0
        );
        assert_eq!(
            s.clear_notifications(NoticeCleanup::All { through_ms: 15 })
                .unwrap(),
            1
        );
        assert_eq!(s.notification("permission").unwrap().status, "open");
        assert_eq!(s.unread_notifications().unwrap(), 1);
        assert_eq!(
            s.clear_notifications(NoticeCleanup::One { id: "new".into() })
                .unwrap(),
            1
        );
        assert_eq!(s.unread_notifications().unwrap(), 0);
        assert_eq!(s.managed_tasks().unwrap().len(), 1);
    }

    #[test]
    fn read_session_covers_other_pages_without_reading_new_results_or_open_requests() {
        let mut store = Store::open(":memory:").unwrap();
        let mut n = notice("first", "completed");
        n.status = "completed".into();
        for i in 0..70 {
            n.id = format!("result-{i}");
            n.created_at_ms = i;
            store.save_workbench_effect(&task(), &n).unwrap();
        }
        store
            .save_workbench_effect(&task(), &notice("open", "attention"))
            .unwrap();
        assert_eq!(
            store
                .read_session_results("task", "other", 100, 100)
                .unwrap(),
            0
        );
        assert_eq!(
            store
                .read_session_results("task", "epoch", 68, 100)
                .unwrap(),
            69
        );
        assert_eq!(store.unread_notifications().unwrap(), 2);
        let plan = store
            .connection
            .prepare(&format!("EXPLAIN QUERY PLAN {READ_SESSION_SQL}"))
            .unwrap()
            .query_row(params!["task", "epoch", 68, 100], |row| {
                row.get::<_, String>(3)
            })
            .unwrap();
        assert!(plan.contains("workbench_notifications_task"), "{plan}");
    }

    #[test]
    fn failed_notice_keeps_original_diagnostic_out_of_previews() {
        let mut store = Store::open(":memory:").unwrap();
        let mut task = task();
        task.error = Some("original error".into());
        let mut n = notice("failed", "failed");
        n.status = "failed".into();
        store.save_workbench_effect(&task, &n).unwrap();
        task.error = Some("later error".into());
        store.save_workbench_effect(&task, &n).unwrap();
        let detail = store.notice_detail("failed", false).unwrap();
        assert_eq!(detail["error"], "original error");
        assert!(detail["answer"].is_null() && detail["summary"].is_null());
    }

    #[test]
    fn notification_effect_is_atomic_and_deduplication_preserves_read_state() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("notifications.db");
        let mut store = Store::open(&path).unwrap();
        store.connection.execute_batch("CREATE TRIGGER reject_notice BEFORE INSERT ON workbench_notifications BEGIN SELECT RAISE(ABORT,'fixture failure'); END;").unwrap();
        assert!(
            store
                .save_workbench_effect(&task(), &notice("request", "attention"))
                .is_err()
        );
        assert!(store.managed_tasks().unwrap().is_empty());
        store
            .connection
            .execute_batch("DROP TRIGGER reject_notice;")
            .unwrap();
        store
            .save_workbench_effect(&task(), &notice("request", "attention"))
            .unwrap();
        store.read_notification("request", 11).unwrap();
        let mut resolved = notice("request", "attention");
        resolved.status = "resolved".into();
        resolved.created_at_ms = 20;
        store.save_workbench_effect(&task(), &resolved).unwrap();
        drop(store);
        let store = Store::open(path).unwrap();
        let notices = store.notifications(i64::MAX, "").unwrap();
        assert_eq!(notices.len(), 1);
        assert_eq!(notices[0].status, "resolved");
        assert_eq!(notices[0].created_at_ms, 10);
        assert_eq!(notices[0].read_at_ms, Some(11));
        assert_eq!(store.unread_notifications().unwrap(), 0);
    }

    #[test]
    fn notifications_page_without_gaps_at_equal_timestamps_and_close_stale_attention() {
        let mut store = Store::open(":memory:").unwrap();
        let plans = store
            .connection
            .prepare(&format!("EXPLAIN QUERY PLAN {NOTICE_PAGE_SQL}"))
            .unwrap()
            .query_map(params![10, "request-010"], |row| row.get::<_, String>(3))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert_eq!(
            plans
                .iter()
                .filter(|plan| plan.contains(
                    "SEARCH workbench_notifications USING INDEX workbench_notifications_time"
                ))
                .count(),
            2,
            "both cursor branches use indexed ranges: {plans:?}"
        );
        for i in 0..70 {
            store
                .save_workbench_effect(&task(), &notice(&format!("request-{i:03}"), "attention"))
                .unwrap();
        }
        let first = store.notifications(i64::MAX, "").unwrap();
        assert_eq!(first.len(), 64);
        let last = first.last().unwrap();
        let second = store.notifications(last.created_at_ms, &last.id).unwrap();
        assert_eq!(second.len(), 6);
        assert_eq!(store.read_all_notifications(11).unwrap(), 70);
        assert_eq!(store.unread_notifications().unwrap(), 0);
        assert_eq!(store.notification("request-000").unwrap().status, "open");
        assert_eq!(store.read_all_notifications(12).unwrap(), 0);
        assert!(
            second
                .iter()
                .all(|item| !first.iter().any(|old| old.id == item.id))
        );
        store
            .save_workbench_effect(&task(), &notice("done", "completed"))
            .unwrap();
        assert_eq!(
            store.notification("request-000").unwrap().status,
            "obsolete"
        );
        store
            .save_workbench_effect(&task(), &notice("later-request", "attention"))
            .unwrap();
        let mut archived = task();
        archived.status = "archived".into();
        store.save_managed_task(&archived).unwrap();
        assert_eq!(
            store.notification("later-request").unwrap().status,
            "obsolete"
        );
    }
}
