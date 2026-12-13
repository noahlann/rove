PRAGMA user_version = 4;
CREATE TABLE files (
    id TEXT PRIMARY KEY,
    task_id TEXT NOT NULL,
    owner TEXT NOT NULL,
    name TEXT NOT NULL,
    size INTEGER NOT NULL CHECK(size >= 0 AND size <= 10485760),
    received INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL CHECK(state IN ('uploading','ready','cancelled','expired')),
    sha256 TEXT,
    created_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL
);
CREATE INDEX files_task ON files(task_id,created_at_ms DESC,id);
CREATE INDEX files_expiry ON files(state,expires_at_ms,id);
CREATE INDEX files_owner ON files(owner,state);
