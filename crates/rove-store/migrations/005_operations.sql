PRAGMA user_version = 5;
CREATE TABLE file_references (file_id TEXT NOT NULL, command_id TEXT NOT NULL, PRIMARY KEY(file_id,command_id));
CREATE TABLE audit (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    actor TEXT NOT NULL, method TEXT NOT NULL, target TEXT NOT NULL,
    status INTEGER NOT NULL, command_id TEXT, created_at_ms INTEGER NOT NULL
);
CREATE INDEX audit_time ON audit(created_at_ms,sequence);
CREATE TABLE terminal_records (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, workspace TEXT NOT NULL,
    profile TEXT NOT NULL, created_at_ms INTEGER NOT NULL, closed_at_ms INTEGER
);
