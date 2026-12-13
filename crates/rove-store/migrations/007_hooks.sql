PRAGMA user_version = 7;
CREATE TABLE hook_sessions (
    id TEXT PRIMARY KEY, provider TEXT NOT NULL, native_session_id TEXT NOT NULL,
    runtime_hint TEXT NOT NULL, last_event_id TEXT NOT NULL, kind TEXT NOT NULL,
    occurred_at_ms INTEGER NOT NULL, received_at_ms INTEGER NOT NULL, context TEXT NOT NULL
);
CREATE INDEX hook_sessions_time ON hook_sessions(received_at_ms DESC,id);
