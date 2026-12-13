use super::{Store, StoreError};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct StoredFile {
    pub id: String,
    pub task_id: String,
    pub owner: String,
    pub name: String,
    pub size: i64,
    pub received: i64,
    pub state: String,
    pub sha256: Option<String>,
    pub created_at_ms: i64,
    pub expires_at_ms: i64,
}
fn record(row: &rusqlite::Row<'_>) -> rusqlite::Result<StoredFile> {
    Ok(StoredFile {
        id: row.get(0)?,
        task_id: row.get(1)?,
        owner: row.get(2)?,
        name: row.get(3)?,
        size: row.get(4)?,
        received: row.get(5)?,
        state: row.get(6)?,
        sha256: row.get(7)?,
        created_at_ms: row.get(8)?,
        expires_at_ms: row.get(9)?,
    })
}
impl Store {
    pub fn reserve_file(&mut self, file: &StoredFile) -> Result<(), StoreError> {
        if file.size < 0 || file.size > 10 * 1024 * 1024 || file.name.len() > 255 {
            return Err(StoreError::InvalidLimit);
        }
        let tx = self.connection.transaction()?;
        let (count, bytes): (i64, i64) = tx.query_row(
            "SELECT count(*),COALESCE(sum(CASE WHEN state IN ('uploading','ready') THEN size ELSE 0 END),0) FROM files",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        let uploads: i64 = tx.query_row(
            "SELECT count(*) FROM files WHERE owner=?1 AND state='uploading'",
            [&file.owner],
            |row| row.get(0),
        )?;
        if count >= 128 || bytes + file.size > 256 * 1024 * 1024 || uploads >= 2 {
            return Err(StoreError::Capacity(
                "files: 128 records, 256 MiB, two incomplete uploads per device; cancel an unused upload or wait for maintenance",
            ));
        }
        tx.execute("INSERT INTO files(id,task_id,owner,name,size,state,created_at_ms,expires_at_ms) VALUES (?1,?2,?3,?4,?5,'uploading',?6,?7)",params![file.id,file.task_id,file.owner,file.name,file.size,file.created_at_ms,file.expires_at_ms])?;
        tx.commit()?;
        Ok(())
    }
    pub fn file(&self, id: &str) -> Result<StoredFile, StoreError> {
        Ok(self.connection.query_row("SELECT id,task_id,owner,name,size,received,state,sha256,created_at_ms,expires_at_ms FROM files WHERE id=?1",[id],record).optional()?.ok_or(StoreError::NotFound)?)
    }
    pub fn files(&self, task: &str) -> Result<Vec<StoredFile>, StoreError> {
        let mut query=self.connection.prepare("SELECT id,task_id,owner,name,size,received,state,sha256,created_at_ms,expires_at_ms FROM files WHERE task_id=?1 AND state IN ('uploading','ready') ORDER BY created_at_ms DESC,id LIMIT 128")?;
        Ok(query
            .query_map([task], record)?
            .collect::<Result<Vec<_>, _>>()?)
    }
    pub fn progress_file(
        &mut self,
        id: &str,
        offset: i64,
        end: i64,
        digest: Option<&str>,
    ) -> Result<StoredFile, StoreError> {
        if self.connection.execute("UPDATE files SET received=?3,sha256=?4,state=CASE WHEN ?4 IS NULL THEN 'uploading' ELSE 'ready' END WHERE id=?1 AND state='uploading' AND received=?2 AND ?3>=?2 AND ?3<=size AND (?4 IS NULL OR ?3=size)",params![id,offset,end,digest])?!=1{return Err(StoreError::CommandConflict);}
        self.file(id)
    }
    pub fn cancel_file(&mut self, id: &str, owner: &str) -> Result<(), StoreError> {
        if self.connection.execute(
            "UPDATE files SET state='cancelled' WHERE id=?1 AND owner=?2 AND NOT EXISTS(SELECT 1 FROM file_references WHERE file_id=?1)",
            params![id, owner],
        )? != 1
        {
            return Err(StoreError::NotFound);
        }
        Ok(())
    }
    pub fn expire_files(&mut self, now: i64) -> Result<Vec<String>, StoreError> {
        let tx = self.connection.transaction()?;
        let ids = {
            let mut q=tx.prepare("SELECT id FROM files WHERE state='uploading' AND expires_at_ms<=?1 ORDER BY expires_at_ms,id LIMIT 32")?;
            q.query_map([now], |row| row.get::<_, String>(0))?
                .collect::<Result<Vec<_>, _>>()?
        };
        for id in &ids {
            tx.execute("UPDATE files SET state='expired' WHERE id=?1", [id])?;
        }
        tx.commit()?;
        Ok(ids)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn file(id: &str, owner: &str) -> StoredFile {
        StoredFile {
            id: id.into(),
            task_id: "task".into(),
            owner: owner.into(),
            name: "fixture.txt".into(),
            size: 1024,
            received: 0,
            state: "uploading".into(),
            sha256: None,
            created_at_ms: 1,
            expires_at_ms: 1000,
        }
    }
    #[test]
    fn quota_counts_cancelled_metadata_and_maintenance_frees_only_reclaimed_slots() {
        let mut store = Store::open(":memory:").unwrap();
        store.reserve_file(&file("one", "device")).unwrap();
        store.reserve_file(&file("two", "device")).unwrap();
        assert!(matches!(
            store.reserve_file(&file("three", "device")),
            Err(StoreError::Capacity(_))
        ));
        store.cancel_file("one", "device").unwrap();
        store.reserve_file(&file("three", "device")).unwrap();
        store.connection.execute_batch("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<125) INSERT INTO files(id,task_id,owner,name,size,state,created_at_ms,expires_at_ms) SELECT printf('%032x',x),'task','fixture','n',0,'cancelled',1,1 FROM n;").unwrap();
        assert!(matches!(
            store.reserve_file(&file("four", "other")),
            Err(StoreError::Capacity(_))
        ));
        for id in store.maintenance_batch(2).unwrap() {
            store.forget_file_tombstone(&id).unwrap();
        }
        store.reserve_file(&file("four", "other")).unwrap();
        assert_eq!(store.file("two").unwrap().state, "uploading");
    }
}
