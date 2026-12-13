PRAGMA user_version = 3;

CREATE TABLE app_settings (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
CREATE TABLE device_tickets (
    hash TEXT PRIMARY KEY,
    scope TEXT NOT NULL CHECK(scope IN ('read', 'control')),
    expires_at_ms INTEGER NOT NULL,
    consumed_at_ms INTEGER
);
CREATE INDEX device_tickets_expiry ON device_tickets(expires_at_ms);
CREATE TABLE devices (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    scope TEXT NOT NULL CHECK(scope IN ('read', 'control')),
    created_at_ms INTEGER NOT NULL,
    revoked_at_ms INTEGER
);
CREATE TABLE workbench_notifications (
    id TEXT PRIMARY KEY,
    task_id TEXT NOT NULL,
    runtime_epoch TEXT NOT NULL,
    kind TEXT NOT NULL,
    status TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    read_at_ms INTEGER
);
CREATE INDEX workbench_notifications_time ON workbench_notifications(created_at_ms DESC, id);
CREATE INDEX workbench_notifications_task ON workbench_notifications(task_id, status);
