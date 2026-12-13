PRAGMA user_version = 2;

CREATE TABLE managed_tasks (
    task_id TEXT PRIMARY KEY,
    updated_at_ms INTEGER NOT NULL,
    snapshot TEXT NOT NULL
);

CREATE TABLE managed_commands (
    command_id TEXT PRIMARY KEY,
    runtime_epoch TEXT NOT NULL,
    task_id TEXT,
    payload TEXT NOT NULL,
    receipt TEXT NOT NULL,
    accepted_at_ms INTEGER NOT NULL
);
CREATE INDEX managed_commands_task ON managed_commands(task_id);
