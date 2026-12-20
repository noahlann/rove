use crate::{Store, StoreError};
use rusqlite::{OptionalExtension, params};
use serde_json::{Value, json};

pub struct PushJob {
    pub id: String,
    pub device: String,
    pub fingerprint: String,
    pub ciphertext: Vec<u8>,
    pub route: String,
    pub machine: String,
    pub kind: String,
    pub expires: i64,
    pub attempt: i64,
    pub preview: bool,
    pub sound: bool,
    pub provider: Option<String>,
    pub workspace: Option<String>,
    pub summary: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn push_per_pairing_retry_rotation_expiry_and_revocation() {
        let mut store = Store::open(":memory:").unwrap();
        store.save_setting("machine_id", "machine").unwrap();
        for device in ["alice", "bob"] {
            store.create_ticket(device, "read", 3000, 0).unwrap();
            store
                .exchange_ticket(device, device, device, device, 1)
                .unwrap();
            store
                .set_push(device, Some((device, b"sealed")), None)
                .unwrap();
        }
        let mut input = json!({"provider":"claude","native_session_id":"s","native_event_id":"native-1","kind":"permission_requested","occurred_at_ms":10,"context":{"message":"private"}});
        let n = store.save_hook("key", "e1", &input, 10).unwrap().unwrap();
        assert!(store.save_hook("key", "e1", &input, 11).unwrap().is_none());
        let a = store.claim_push(12).unwrap().unwrap();
        assert!(a.sound);
        assert_eq!(a.device, "alice");
        let detail = store.notice_detail(&a.route, true).unwrap();
        assert_eq!(n.route.as_deref(), Some(a.route.as_str()));
        assert_eq!(detail["observation"]["context"]["message"], "private");
        assert_eq!(detail["id"], n.id);
        let b = store.claim_push(12).unwrap().unwrap();
        assert_eq!(b.device, "bob");
        store.finish_push(&a, Some("503"), true, false, 12).unwrap();
        store.finish_push(&b, None, false, false, 12).unwrap();
        assert!(store.claim_push(5011).unwrap().is_none());
        store
            .save_setting("notification_preferences", r#"{"notify_sound":false}"#)
            .unwrap();
        let again = store.claim_push(5012).unwrap().unwrap();
        assert!(!again.sound);
        assert_eq!((again.device.as_str(), again.attempt), ("alice", 2));
        store
            .set_push("alice", Some(("new", b"new-token")), None)
            .unwrap();
        store.finish_push(&again, None, false, true, 5012).unwrap();
        assert!(store.push_enabled("alice").unwrap());
        store.revoke_device("alice", 5013).unwrap();
        assert!(!store.push_enabled("alice").unwrap());
        input["kind"] = json!("turn_stopped");
        input["native_event_id"] = json!("native-2");
        input["occurred_at_ms"] = json!(6000);
        store.save_hook("key", "e2", &input, 6000).unwrap();
        assert_eq!(store.notification(&n.id).unwrap().status, "obsolete");
        assert!(store.claim_push(606001).unwrap().is_none());
        assert_eq!(store.notifications(i64::MAX, "").unwrap().len(), 2);
        assert!(store.managed_tasks().unwrap().is_empty());
    }
    #[test]
    fn push_ignores_managed_codex_duplicate_and_honors_waiting_preferences() {
        let mut s = Store::open(":memory:").unwrap();
        s.save_setting("machine_id", "machine").unwrap();
        s.connection
            .execute(
                "INSERT INTO managed_tasks(task_id,snapshot,updated_at_ms) VALUES ('s','{}',1)",
                [],
            )
            .unwrap();
        s.connection
            .execute(
                "UPDATE managed_tasks SET snapshot=json_object('status','running')",
                [],
            )
            .unwrap();
        let mut input = json!({"provider":"codex","native_session_id":"s","native_event_id":"ev","kind":"notification","occurred_at_ms":10,"context":{}});
        assert!(s.save_hook("a", "1", &input, 10).unwrap().is_none());
        s.create_ticket("ticket", "control", 100, 0).unwrap();
        s.exchange_ticket("ticket", "t", "id", "name", 1).unwrap();
        s.set_push("id", Some(("a", b"sealed")), None).unwrap();
        s.save_setting("notification_preferences", r#"{"notify_waiting":false}"#)
            .unwrap();
        input["provider"] = json!("gemini");
        assert!(s.save_hook("b", "2", &input, 10).unwrap().is_some());
        assert!(s.claim_push(11).unwrap().is_none());
        assert!(s.delivery_batch(11).unwrap().is_empty());
    }
}

impl Store {
    pub fn expire_native_prompts(&mut self) -> Result<(), StoreError> {
        self.connection.execute("UPDATE workbench_notifications SET status='obsolete' WHERE task_id='native-permission' AND status='open'",[])?;
        Ok(())
    }
    pub fn native_prompt(
        &mut self,
        id: &str,
        now: i64,
        expires: i64,
        status: &str,
    ) -> Result<crate::WebNotification, StoreError> {
        let tx = self.connection.transaction()?;
        if status == "open" {
            tx.execute("INSERT INTO workbench_notifications(id,task_id,runtime_epoch,kind,status,created_at_ms) VALUES (?1,'native-permission',?1,'native_permission','open',?2)",params![id,now])?;
            tx.execute("INSERT INTO notification_deliveries(id,next_attempt_ms,expires_at_ms,updated_at_ms) VALUES (?1,?2,?3,?2)",params![id,now,expires])?;
        } else {
            tx.execute("UPDATE workbench_notifications SET status=?2 WHERE id=?1 AND task_id='native-permission' AND status='open'",params![id,status])?;
            tx.execute("DELETE FROM workbench_notifications WHERE id IN (SELECT id FROM workbench_notifications WHERE status<>'open' ORDER BY created_at_ms DESC,id LIMIT 64 OFFSET 256)",[])?;
        }
        tx.commit()?;
        self.notification(id)
    }
    pub(crate) fn push_counts(&self) -> Result<Value, StoreError> {
        let mut q = self
            .connection
            .prepare("SELECT state,count(*) FROM push_jobs GROUP BY state")?;
        let rows = q
            .query_map([], |r| {
                Ok(json!({"state":r.get::<_,String>(0)?,"count":r.get::<_,i64>(1)?}))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(json!(rows))
    }
    pub fn push_enabled(&self, device: &str) -> Result<bool, StoreError> {
        Ok(self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM push_targets WHERE device=?1)",
            [device],
            |r| r.get(0),
        )?)
    }

    pub fn push_preview(&self, device: &str) -> Result<bool, StoreError> {
        Ok(self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM push_targets WHERE device=?1 AND preview=1)",
            [device],
            |r| r.get(0),
        )?)
    }

    pub fn set_push(
        &mut self,
        device: &str,
        target: Option<(&str, &[u8])>,
        preview: Option<bool>,
    ) -> Result<(), StoreError> {
        if !self.device_active(device)? {
            return Err(StoreError::NotFound);
        }
        let tx = self.connection.transaction()?;
        if let Some((fingerprint, ciphertext)) = target {
            if ciphertext.len() > 4124 {
                return Err(StoreError::InvalidLimit);
            }
            // Moving a token to a new pairing cancels the old pairing's jobs.
            tx.execute(
                "DELETE FROM push_targets WHERE fingerprint=?1 AND device<>?2",
                params![fingerprint, device],
            )?;
            tx.execute("INSERT INTO push_targets(device,fingerprint,ciphertext) VALUES (?1,?2,?3)
              ON CONFLICT(device) DO UPDATE SET fingerprint=excluded.fingerprint,ciphertext=excluded.ciphertext",params![device,fingerprint,ciphertext])?;
            if let Some(value) = preview {
                tx.execute(
                    "UPDATE push_targets SET preview=?2 WHERE device=?1",
                    params![device, value],
                )?;
            }
        } else {
            tx.execute("DELETE FROM push_targets WHERE device=?1", [device])?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn notice_detail(&self, key: &str, by_route: bool) -> Result<Value, StoreError> {
        let id = if by_route {
            self.connection
                .query_row("SELECT id FROM notice_routes WHERE route=?1", [key], |r| {
                    r.get::<_, String>(0)
                })
                .optional()?
                .ok_or(StoreError::NotFound)?
        } else {
            key.to_owned()
        };
        let mut value = serde_json::to_value(self.notification(&id)?)?;
        if value["kind"] == "completed" || value["kind"] == "failed" {
            if let Some((text, truncated)) = self
                .connection
                .query_row(
                    "SELECT answer,truncated FROM notice_answers WHERE id=?1",
                    [&id],
                    |row| Ok((row.get::<_, String>(0)?, row.get::<_, bool>(1)?)),
                )
                .optional()?
            {
                let field = if value["kind"] == "failed" {
                    "error"
                } else {
                    "answer"
                };
                value[field] = json!(text);
                value["truncated"] = json!(truncated);
            }
        }
        if let Some((history, request, turn)) = self
            .connection
            .query_row(
                "SELECT history_generation,request_id,turn_id FROM notice_routes WHERE id=?1",
                [&id],
                |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, Option<String>>(2)?,
                    ))
                },
            )
            .optional()?
        {
            value["history_generation"] = json!(history);
            value["request_id"] = json!(request);
            value["turn_id"] = json!(turn);
        }
        if let Some(hook) = value["task_id"]
            .as_str()
            .and_then(|s| s.strip_prefix("hook:"))
        {
            let latest=self.connection.query_row("SELECT provider,native_session_id,kind,occurred_at_ms,context FROM hook_sessions WHERE id=?1",[hook],|r|Ok(json!({
                "provider":r.get::<_,String>(0)?, "native_session_id":r.get::<_,String>(1)?,
                "kind":r.get::<_,String>(2)?, "occurred_at_ms":r.get::<_,i64>(3)?,
                "context":serde_json::from_str::<Value>(&r.get::<_,String>(4)?).unwrap_or_default()
            }))).optional()?;
            value["observation"] = json!(latest);
        }
        Ok(value)
    }

    pub fn claim_push(&mut self, now: i64) -> Result<Option<PushJob>, StoreError> {
        let Some(machine) = self.setting("machine_id")? else {
            return Ok(None);
        };
        let prefs: Value = self
            .setting("notification_preferences")?
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        let tx = self.connection.transaction()?;
        let mut job = None;
        for _ in 0..32 {
            let row=tx.query_row("SELECT j.id,j.device,t.fingerprint,t.ciphertext,r.route,n.kind,j.expires_ms,j.attempts,n.status,n.read_at_ms IS NOT NULL,t.preview,n.provider,n.workspace_name,CASE WHEN t.preview THEN n.summary END
                FROM push_jobs j JOIN push_targets t ON j.device=t.device JOIN notice_routes r ON j.id=r.id
                JOIN workbench_notifications n ON n.id=j.id WHERE j.state='pending' AND j.next_ms<=?1
                ORDER BY j.next_ms,j.id,j.device LIMIT 1",[now],|r|Ok((PushJob{
                    id:r.get(0)?,device:r.get(1)?,fingerprint:r.get(2)?,ciphertext:r.get(3)?,route:r.get(4)?,
                    machine:machine.clone(),kind:r.get(5)?,expires:r.get(6)?,attempt:r.get::<_,i64>(7)?+1,
                    preview:r.get(10)?,provider:r.get(11)?,workspace:r.get(12)?,summary:r.get(13)?,
                    sound:prefs["notify_sound"] != false
                },r.get::<_,String>(8)?,r.get::<_,bool>(9)?))).optional()?;
            let Some((item, status, read)) = row else {
                break;
            };
            let pref = if status == "open" {
                "notify_waiting"
            } else {
                "notify_finished"
            };
            if read
                || item.expires <= now
                || item.attempt > 5
                || matches!(status.as_str(), "obsolete" | "resolved")
                || prefs[pref] == false
            {
                tx.execute(
                    "UPDATE push_jobs SET state='obsolete' WHERE id=?1 AND device=?2",
                    params![item.id, item.device],
                )?;
                continue;
            }
            tx.execute(
                "UPDATE push_jobs SET attempts=?3,next_ms=?4 WHERE id=?1 AND device=?2",
                params![item.id, item.device, item.attempt, now + 15000],
            )?;
            job = Some(item);
            break;
        }
        tx.commit()?;
        Ok(job)
    }

    pub fn finish_push(
        &mut self,
        job: &PushJob,
        failure: Option<&str>,
        retry: bool,
        invalid_token: bool,
        now: i64,
    ) -> Result<(), StoreError> {
        if invalid_token {
            self.connection.execute(
                "DELETE FROM push_targets WHERE device=?1 AND fingerprint=?2",
                params![job.device, job.fingerprint],
            )?;
            return Ok(());
        }
        let delay = [5000, 30000, 120000, 240000, 600000][job.attempt.clamp(1, 5) as usize - 1];
        let state = if failure.is_none() {
            "provider_accepted"
        } else if retry && job.attempt < 5 && now + delay < job.expires {
            "pending"
        } else {
            "failed"
        };
        self.connection.execute("UPDATE push_jobs SET state=?4,next_ms=?5,last_error=?6 WHERE id=?1 AND device=?2 AND attempts=?3
            AND EXISTS(SELECT 1 FROM push_targets WHERE device=?2 AND fingerprint=?7)",
            params![job.id,job.device,job.attempt,state,now+delay,failure,job.fingerprint])?;
        Ok(())
    }
}
