use super::{Store, StoreError};
use rusqlite::{OptionalExtension, params};
use serde_json::{Value, json};
impl Store {
    pub fn terminal_started(
        &mut self,
        id: &str,
        name: &str,
        path: &str,
        profile: &str,
        receipt: &rove_core::workbench::WorkReceipt,
        now: i64,
    ) -> Result<(), StoreError> {
        let tx = self.connection.transaction()?;
        tx.execute("INSERT INTO terminal_records(id,name,workspace,profile,created_at_ms) VALUES (?1,?2,?3,?4,?5) ON CONFLICT(id) DO NOTHING",params![id,name,path,profile,now])?;
        tx.execute(
            "UPDATE managed_commands SET receipt=?2 WHERE command_id=?1",
            params![receipt.command_id, serde_json::to_string(receipt)?],
        )?;
        tx.commit()?;
        Ok(())
    }
    pub fn begin_audit(
        &mut self,
        actor: &str,
        method: &str,
        target: &str,
        command: Option<&str>,
        now: i64,
    ) -> Result<i64, StoreError> {
        self.audit(actor, method, target, 102, command, now)?;
        Ok(self.connection.last_insert_rowid())
    }
    pub fn finish_audit(&mut self, id: i64, status: u16) -> Result<(), StoreError> {
        self.connection.execute(
            "UPDATE audit SET status=?2 WHERE sequence=?1",
            params![id, status],
        )?;
        Ok(())
    }
    pub fn operational_status(&self) -> Result<Value, StoreError> {
        let pages: i64 = self
            .connection
            .pragma_query_value(None, "page_count", |row| row.get(0))?;
        let page_size: i64 = self
            .connection
            .pragma_query_value(None, "page_size", |row| row.get(0))?;
        let files: (i64, i64) = self.connection.query_row(
            "SELECT count(*),COALESCE(sum(size),0) FROM files WHERE state IN ('uploading','ready')",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        let mut query = self
            .connection
            .prepare("SELECT state,count(*) FROM notification_deliveries GROUP BY state")?;
        let deliveries = query
            .query_map([], |row| {
                Ok(json!({"state":row.get::<_,String>(0)?,"count":row.get::<_,i64>(1)?}))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(
            json!({"schema":10,"sqlite_bytes":pages*page_size,"files":{"active":files.0,"reserved_bytes":files.1,"max_count":128,"max_bytes":268435456},"deliveries":deliveries,"push_jobs":self.push_counts()?}),
        )
    }
    pub fn save_hook(
        &mut self,
        id: &str,
        event: &str,
        input: &Value,
        received: i64,
    ) -> Result<Option<crate::WebNotification>, StoreError> {
        let context = input["context"].to_string();
        if context.len() > 8192 {
            return Err(StoreError::InvalidLimit);
        }
        let tx = self.connection.transaction()?;
        let changed=tx.execute("INSERT INTO hook_sessions(id,provider,native_session_id,runtime_hint,last_event_id,kind,occurred_at_ms,received_at_ms,context) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9) ON CONFLICT(id) DO UPDATE SET runtime_hint=excluded.runtime_hint,last_event_id=excluded.last_event_id,kind=excluded.kind,occurred_at_ms=excluded.occurred_at_ms,received_at_ms=excluded.received_at_ms,context=excluded.context WHERE hook_sessions.last_event_id<>excluded.last_event_id AND excluded.occurred_at_ms>=hook_sessions.occurred_at_ms",params![id,input["provider"].as_str(),input["native_session_id"].as_str(),input["runtime_hint"].as_str().unwrap_or_default(),input["native_event_id"].as_str(),input["kind"].as_str(),input["occurred_at_ms"].as_i64(),received,context])?;
        if changed == 0 {
            return Ok(None);
        }
        let task = format!("hook:{id}");
        let notice = format!("hook:{event}");
        let duplicate: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM notification_deliveries WHERE id=?1)",
            [&notice],
            |r| r.get(0),
        )?;
        if duplicate {
            return Ok(None);
        }
        let native:bool=input["provider"]=="codex" && tx.query_row("SELECT EXISTS(SELECT 1 FROM managed_tasks WHERE task_id=?1 AND json_extract(snapshot,'$.status') NOT IN ('archived','offline'))",[input["native_session_id"].as_str()], |r|r.get(0))?;
        let kind = input["kind"].as_str().unwrap_or_default();
        let status = match kind {
            "permission_requested" | "notification" => Some("open"),
            "failed" => Some("failed"),
            "turn_stopped" => Some("stopped"),
            _ => None,
        };
        tx.execute("UPDATE workbench_notifications SET status='obsolete' WHERE task_id=?1 AND status='open'",[&task])?;
        let mut saved = None;
        if let Some(status) = status.filter(|_| {
            !native && input["occurred_at_ms"].as_i64().unwrap_or(0) > received - 600000
        }) {
            // Only the daemon's accepted launch receipt can bind a hook to a pane.
            let terminal = if let Some(launch) = input["runtime_hint"]
                .as_str()
                .and_then(|h| h.strip_prefix("rove-launch:"))
            {
                tx.query_row(
                    "SELECT t.id,t.name,t.workspace FROM managed_commands c
                     JOIN terminal_records t ON t.id=json_extract(c.receipt,'$.task_id')
                     WHERE c.command_id=?1 AND c.task_id='terminal-launch'
                       AND json_extract(c.receipt,'$.status')='native_accepted'
                       AND t.profile=?2 AND t.closed_at_ms IS NULL",
                    params![launch, input["provider"].as_str()],
                    |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, String>(2)?,
                        ))
                    },
                )
                .optional()?
            } else {
                None
            };
            let workspace = terminal
                .as_ref()
                .map(|t| t.2.as_str())
                .or_else(|| input["context"]["cwd"].as_str())
                .and_then(|path| std::path::Path::new(path).file_name()?.to_str())
                .map(|name| name.chars().take(48).collect::<String>());
            let n = crate::WebNotification {
                id: notice,
                task_id: task,
                runtime_epoch: "observation".into(),
                kind: format!("hook_{kind}"),
                status: status.into(),
                created_at_ms: received,
                read_at_ms: None,
                route: None,
                provider: input["provider"].as_str().map(str::to_owned),
                workspace_name: workspace,
                terminal_id: terminal.as_ref().map(|t| t.0.clone()),
                summary: input["context"]["message"]
                    .as_str()
                    .map(|msg| msg.chars().take(108).collect()),
                result_title: terminal.map(|t| t.1),
            };
            tx.execute("INSERT INTO workbench_notifications(id,task_id,runtime_epoch,kind,status,created_at_ms,provider,workspace_name,result_title,summary) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",params![n.id,n.task_id,n.runtime_epoch,n.kind,n.status,received,n.provider,n.workspace_name,n.result_title,n.summary])?;
            tx.execute("INSERT INTO notification_deliveries(id,next_attempt_ms,expires_at_ms,updated_at_ms) VALUES (?1,?2,?3,?2)",params![n.id,received,input["occurred_at_ms"].as_i64().unwrap_or(received).min(received)+600000])?;
            let mut stored = crate::management::current_notice(&tx, &n.id)?;
            stored.terminal_id = n.terminal_id;
            saved = Some(stored);
        }
        tx.execute("UPDATE workbench_notifications SET status='obsolete' WHERE status='open' AND task_id IN (SELECT 'hook:'||id FROM hook_sessions ORDER BY received_at_ms DESC,id LIMIT 32 OFFSET 32)",[])?;
        tx.execute("DELETE FROM workbench_notifications WHERE id IN (SELECT id FROM workbench_notifications WHERE status<>'open' ORDER BY created_at_ms DESC,id LIMIT 64 OFFSET 256)", [])?;
        tx.execute("DELETE FROM hook_sessions WHERE id IN (SELECT id FROM hook_sessions ORDER BY received_at_ms DESC,id LIMIT 32 OFFSET 32)",[])?;
        tx.commit()?;
        Ok(saved)
    }
    pub fn hook_sessions(&self) -> Result<Vec<Value>, StoreError> {
        let mut query=self.connection.prepare("SELECT id,provider,native_session_id,runtime_hint,last_event_id,kind,occurred_at_ms,received_at_ms,context FROM hook_sessions ORDER BY received_at_ms DESC,id LIMIT 32")?;
        Ok(query.query_map([],|row|Ok(json!({"id":row.get::<_,String>(0)?,"provider":row.get::<_,String>(1)?,"native_session_id":row.get::<_,String>(2)?,"runtime_hint":row.get::<_,String>(3)?,"last_event_id":row.get::<_,String>(4)?,"kind":row.get::<_,String>(5)?,"occurred_at_ms":row.get::<_,i64>(6)?,"received_at_ms":row.get::<_,i64>(7)?,"context":serde_json::from_str::<Value>(&row.get::<_,String>(8)?).unwrap_or(Value::Null),"mode":"hook_observation","control":false})))?.collect::<Result<Vec<_>,_>>()?)
    }
    pub fn maintenance_batch(&mut self, now: i64) -> Result<Vec<String>, StoreError> {
        self.expire_files(now)?;
        let mut query = self.connection.prepare("SELECT id FROM files WHERE state IN ('cancelled','expired') ORDER BY state,expires_at_ms,id LIMIT 32")?;
        let garbage = query
            .query_map([], |row| row.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        drop(query);
        self.connection.execute("DELETE FROM audit WHERE sequence IN (SELECT sequence FROM audit ORDER BY sequence DESC LIMIT 128 OFFSET 10000)",[])?;
        self.connection.execute("DELETE FROM device_tickets WHERE hash IN (SELECT hash FROM device_tickets WHERE expires_at_ms<?1 ORDER BY expires_at_ms LIMIT 128)",[now])?;
        self.connection.execute("DELETE FROM notification_deliveries WHERE id IN (SELECT id FROM notification_deliveries WHERE expires_at_ms<?1 ORDER BY expires_at_ms,id LIMIT 128)",[now.saturating_sub(86_400_000)])?;
        Ok(garbage)
    }
    pub fn forget_file_tombstone(&mut self, id: &str) -> Result<(), StoreError> {
        self.connection.execute("DELETE FROM files WHERE id=?1 AND state IN ('cancelled','expired') AND NOT EXISTS(SELECT 1 FROM file_references WHERE file_id=?1)",[id])?;
        Ok(())
    }
    pub fn delivery_batch(&mut self, now: i64) -> Result<Vec<Value>, StoreError> {
        let preferences: Value = self
            .setting("notification_preferences")?
            .and_then(|value| serde_json::from_str(&value).ok())
            .unwrap_or(Value::Null);
        let tx = self.connection.transaction()?;
        let rows = {
            let mut q = tx.prepare("SELECT d.id,d.attempts,n.task_id,n.runtime_epoch,n.kind,n.status FROM notification_deliveries d LEFT JOIN workbench_notifications n ON n.id=d.id WHERE d.state='pending' AND d.next_attempt_ms<=?1 ORDER BY d.next_attempt_ms,d.id LIMIT 32")?;
            q.query_map([now], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, Option<String>>(4)?,
                    row.get::<_, Option<String>>(5)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?
        };
        let mut batch = Vec::new();
        for (id, attempt, task, epoch, kind, status) in rows {
            let expires: i64 = tx.query_row(
                "SELECT expires_at_ms FROM notification_deliveries WHERE id=?1",
                [&id],
                |row| row.get(0),
            )?;
            let enabled = if status.as_deref() == Some("open") {
                preferences["notify_waiting"].as_bool().unwrap_or(true)
            } else {
                preferences["notify_finished"].as_bool().unwrap_or(true)
            };
            if !enabled
                || expires <= now
                || attempt >= 5
                || status
                    .as_deref()
                    .is_none_or(|s| matches!(s, "obsolete" | "resolved"))
            {
                tx.execute("UPDATE notification_deliveries SET state='obsolete',updated_at_ms=?2 WHERE id=?1",params![id,now])?;
                continue;
            }
            tx.execute("UPDATE notification_deliveries SET attempts=attempts+1,next_attempt_ms=?2,updated_at_ms=?3 WHERE id=?1",params![id,now+10000,now])?;
            batch.push(json!({"schema_version":1,"notification_id":id,"task_id":task,"runtime_epoch":epoch,"kind":kind,"attempt":attempt+1}));
        }
        tx.commit()?;
        Ok(batch)
    }
    pub fn finish_delivery(
        &mut self,
        id: &str,
        attempt: i64,
        status: Option<u16>,
        diagnostic: Option<&str>,
        now: i64,
    ) -> Result<(), StoreError> {
        let accepted = status.is_some_and(|s| (200..300).contains(&s));
        let permanent = status.is_some_and(|s| (400..500).contains(&s) && s != 408 && s != 429);
        let state = if accepted {
            "provider_accepted"
        } else if permanent || attempt >= 5 {
            "failed"
        } else {
            "pending"
        };
        let delay = [5000, 30000, 120000, 600000, 1800000][attempt.clamp(1, 5) as usize - 1];
        self.connection.execute("UPDATE notification_deliveries SET state=?2,next_attempt_ms=?3,last_status=?4,last_error=?5,updated_at_ms=?6 WHERE id=?1 AND attempts=?7",params![id,state,now+delay,status,diagnostic,now,attempt])?;
        Ok(())
    }
    pub fn audit(
        &mut self,
        actor: &str,
        method: &str,
        target: &str,
        status: u16,
        command: Option<&str>,
        now: i64,
    ) -> Result<(), StoreError> {
        let tx = self.connection.transaction()?;
        tx.execute("INSERT INTO audit(actor,method,target,status,command_id,created_at_ms) VALUES (?1,?2,?3,?4,?5,?6)",params![actor,method,target,status,command,now])?;
        let cutoff = tx.last_insert_rowid().saturating_sub(10000);
        tx.execute("DELETE FROM audit WHERE sequence IN (SELECT sequence FROM audit WHERE sequence<=?1 ORDER BY sequence LIMIT 128)",[cutoff])?;
        tx.commit()?;
        Ok(())
    }
    pub fn prepare_terminal_journal(&mut self, task: &str) -> Result<(), StoreError> {
        let count: i64 = self.connection.query_row(
            "SELECT count(*) FROM managed_commands WHERE task_id=?1",
            [task],
            |row| row.get(0),
        )?;
        if count >= 480 {
            self.connection.execute("DELETE FROM managed_commands WHERE command_id IN (SELECT command_id FROM managed_commands WHERE task_id=?1 AND rowid<(SELECT rowid FROM managed_commands WHERE task_id=?1 ORDER BY rowid DESC LIMIT 1 OFFSET 255) AND json_extract(receipt,'$.status') IN ('native_accepted','rejected') ORDER BY rowid LIMIT 128)",[task])?;
        }
        Ok(())
    }
    pub fn audits(&self, before: i64) -> Result<Vec<Value>, StoreError> {
        let mut q=self.connection.prepare("SELECT sequence,actor,method,target,status,command_id,created_at_ms FROM audit WHERE sequence<?1 ORDER BY sequence DESC LIMIT 64")?;
        Ok(q.query_map([before],|row|Ok(json!({"sequence":row.get::<_,i64>(0)?.to_string(),"actor":row.get::<_,String>(1)?,"method":row.get::<_,String>(2)?,"target":row.get::<_,String>(3)?,"status":row.get::<_,i64>(4)?,"command_id":row.get::<_,Option<String>>(5)?,"created_at_ms":row.get::<_,i64>(6)?})))?.collect::<Result<Vec<_>,_>>()?)
    }
    pub fn save_terminal(
        &mut self,
        id: &str,
        name: &str,
        workspace: &str,
        profile: &str,
        now: i64,
    ) -> Result<(), StoreError> {
        self.connection.execute("INSERT INTO terminal_records(id,name,workspace,profile,created_at_ms) VALUES (?1,?2,?3,?4,?5) ON CONFLICT(id) DO NOTHING",params![id,name,workspace,profile,now])?;
        Ok(())
    }
    pub fn terminals(&self) -> Result<Vec<Value>, StoreError> {
        let mut q=self.connection.prepare("SELECT id,name,workspace,profile,created_at_ms FROM terminal_records WHERE closed_at_ms IS NULL ORDER BY created_at_ms DESC LIMIT 32")?;
        Ok(q.query_map([],|row|Ok(json!({"id":row.get::<_,String>(0)?,"name":row.get::<_,String>(1)?,"workspace":row.get::<_,String>(2)?,"profile":row.get::<_,String>(3)?,"created_at_ms":row.get::<_,i64>(4)?})))?.collect::<Result<Vec<_>,_>>()?)
    }
    pub fn close_terminal(&mut self, id: &str, now: i64) -> Result<(), StoreError> {
        self.connection.execute(
            "UPDATE terminal_records SET closed_at_ms=?2 WHERE id=?1",
            params![id, now],
        )?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn hook_matches_only_its_accepted_active_terminal() {
        let mut store = Store::open(":memory:").unwrap();
        let mut receipt = rove_core::workbench::WorkReceipt {
            command_id: "launch".into(),
            task_id: Some("terminal-launch".into()),
            status: "dispatching".into(),
            message: None,
        };
        store
            .accept_managed_command("terminal-launch", "{}", &receipt, 1)
            .unwrap();
        receipt.status = "native_accepted".into();
        receipt.task_id = Some("own:%0@1@2@3".into());
        store
            .terminal_started(
                "own:%0@1@2@3",
                "Test",
                "/tmp/project",
                "claude",
                &receipt,
                2,
            )
            .unwrap();
        let mut input = json!({"runtime_hint":"rove-launch:launch","provider":"claude","native_session_id":"session","native_event_id":"ev","kind":"turn_stopped","occurred_at_ms":5,"context":{}});
        let saved = store.save_hook("key", "first", &input, 5).unwrap().unwrap();
        assert_eq!(saved.terminal_id, receipt.task_id);
        assert_eq!(saved.workspace_name.as_deref(), Some("project"));
        assert!(saved.summary.is_none());
        input["provider"] = json!("grok");
        assert!(
            store
                .save_hook("other", "second", &input, 6)
                .unwrap()
                .unwrap()
                .terminal_id
                .is_none()
        );
    }
    #[test]
    fn terminal_launch_registration_and_receipt_commit_atomically() {
        let mut store = Store::open(":memory:").unwrap();
        let mut receipt = rove_core::workbench::WorkReceipt {
            command_id: "launch".into(),
            task_id: Some("terminal-launch".into()),
            status: "dispatching".into(),
            message: None,
        };
        store
            .accept_managed_command("launch", "{}", &receipt, 1)
            .unwrap();
        receipt.status = "native_accepted".into();
        receipt.task_id = Some("own:%0@1@2@3".into());
        store.connection.execute_batch("CREATE TRIGGER reject_terminal BEFORE INSERT ON terminal_records BEGIN SELECT RAISE(ABORT,'fixture rollback'); END;").unwrap();
        assert!(
            store
                .terminal_started("own:%0@1@2@3", "test", "/tmp", "shell", &receipt, 2)
                .is_err()
        );
        assert_eq!(
            store.managed_command("launch").unwrap().unwrap().1.status,
            "dispatching"
        );
        assert!(store.terminals().unwrap().is_empty());
        store
            .connection
            .execute_batch("DROP TRIGGER reject_terminal;")
            .unwrap();
        store
            .terminal_started("own:%0@1@2@3", "test", "/tmp", "shell", &receipt, 2)
            .unwrap();
        assert_eq!(
            store.managed_command("launch").unwrap().unwrap().1.status,
            "native_accepted"
        );
        assert_eq!(store.terminals().unwrap().len(), 1);
    }
    #[test]
    fn delivery_retries_expire_and_distinguish_provider_acceptance_after_reopen() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("store.db");
        let mut store = Store::open(&path).unwrap();
        store.connection.execute("INSERT INTO workbench_notifications(id,task_id,runtime_epoch,kind,status,created_at_ms) VALUES ('n','task','epoch','attention','open',1000)",[]).unwrap();
        store.connection.execute("INSERT INTO notification_deliveries(id,next_attempt_ms,expires_at_ms,updated_at_ms) VALUES ('n',1000,601000,1000)",[]).unwrap();
        assert_eq!(store.delivery_batch(999).unwrap().len(), 0);
        assert_eq!(store.delivery_batch(1000).unwrap()[0]["attempt"], 1);
        assert!(store.delivery_batch(1000).unwrap().is_empty());
        store
            .finish_delivery("n", 1, Some(503), None, 1000)
            .unwrap();
        assert!(store.delivery_batch(5999).unwrap().is_empty());
        assert_eq!(store.delivery_batch(6000).unwrap()[0]["attempt"], 2);
        drop(store);
        let mut store = Store::open(&path).unwrap();
        assert!(store.delivery_batch(15999).unwrap().is_empty());
        assert_eq!(store.delivery_batch(16000).unwrap()[0]["attempt"], 3);
        store
            .finish_delivery("n", 3, Some(202), None, 16000)
            .unwrap();
        assert!(store.delivery_batch(20000).unwrap().is_empty());
        assert_eq!(
            store.operational_status().unwrap()["deliveries"][0]["state"],
            "provider_accepted"
        );
        store.connection.execute("UPDATE notification_deliveries SET state='pending',attempts=0,next_attempt_ms=20000",[]).unwrap();
        store
            .connection
            .execute("UPDATE workbench_notifications SET status='resolved'", [])
            .unwrap();
        assert!(store.delivery_batch(20000).unwrap().is_empty());
        assert_eq!(
            store.operational_status().unwrap()["deliveries"][0]["state"],
            "obsolete"
        );
    }
    #[test]
    fn audit_cursors_and_maintenance_bound_retention_without_deleting_ready_files() {
        let mut store = Store::open(":memory:").unwrap();
        store.connection.execute_batch("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<10140) INSERT INTO audit(actor,method,target,status,created_at_ms) SELECT 'fixture','POST','/v1/tasks',200,x FROM n;").unwrap();
        let page = store.audits(i64::MAX).unwrap();
        assert_eq!(page.len(), 64);
        let next = store
            .audits(page[63]["sequence"].as_str().unwrap().parse().unwrap())
            .unwrap();
        assert_eq!(next[0]["sequence"], "10076");
        store.connection.execute("INSERT INTO files(id,task_id,owner,name,size,state,created_at_ms,expires_at_ms) VALUES ('expired','t','o','n',1,'uploading',1,2),('ready','t','o','n',1,'ready',1,2)",[]).unwrap();
        assert_eq!(store.maintenance_batch(3).unwrap(), vec!["expired"]);
        assert_eq!(store.file("ready").unwrap().state, "ready");
        store.maintenance_batch(3).unwrap();
        assert_eq!(
            store
                .connection
                .query_row::<i64, _, _>("SELECT count(*) FROM audit", [], |row| row.get(0))
                .unwrap(),
            10000
        );
        store.forget_file_tombstone("expired").unwrap();
        assert!(store.file("expired").is_err());
    }
    #[test]
    fn terminal_journal_bounds_long_input_sessions_and_keeps_uncertain_receipts() {
        let mut store = Store::open(":memory:").unwrap();
        store.connection.execute_batch("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<512) INSERT INTO managed_commands(command_id,runtime_epoch,task_id,payload,receipt,accepted_at_ms) SELECT 'input-'||x,'epoch','terminal:fixture','{}',json_object('command_id','input-'||x,'task_id','terminal:fixture','status',CASE WHEN x=1 THEN 'uncertain' ELSE 'native_accepted' END),x FROM n;").unwrap();
        store.prepare_terminal_journal("terminal:fixture").unwrap();
        assert!(store.managed_command("input-1").unwrap().is_some());
        assert!(store.managed_command("input-2").unwrap().is_none());
        assert!(store.managed_command("input-512").unwrap().is_some());
        assert_eq!(
            store
                .connection
                .query_row::<i64, _, _>("SELECT count(*) FROM managed_commands", [], |row| row
                    .get(0))
                .unwrap(),
            384
        );
    }
}
