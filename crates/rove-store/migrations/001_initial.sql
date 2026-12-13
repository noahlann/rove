PRAGMA user_version = 1;

CREATE TABLE sessions (
    session_id TEXT PRIMARY KEY,
    runtime_epoch TEXT NOT NULL,
    machine_id TEXT NOT NULL,
    project TEXT NOT NULL,
    agent TEXT NOT NULL,
    phase TEXT NOT NULL,
    has_pending INTEGER NOT NULL CHECK(has_pending IN (0, 1)),
    last_seq INTEGER NOT NULL DEFAULT 0 CHECK(last_seq >= 0),
    updated_at_ms INTEGER NOT NULL,
    projection TEXT NOT NULL
);
CREATE INDEX sessions_recent ON sessions(updated_at_ms DESC, session_id);

CREATE TABLE events (
    session_id TEXT NOT NULL REFERENCES sessions(session_id),
    sequence INTEGER NOT NULL CHECK(sequence > 0),
    recorded_at_ms INTEGER NOT NULL,
    payload TEXT NOT NULL,
    PRIMARY KEY(session_id, sequence)
) WITHOUT ROWID;

CREATE TABLE commands (
    session_id TEXT NOT NULL REFERENCES sessions(session_id),
    command_id TEXT NOT NULL,
    payload TEXT NOT NULL,
    receipt TEXT NOT NULL,
    accepted_at_ms INTEGER NOT NULL,
    PRIMARY KEY(session_id, command_id)
) WITHOUT ROWID;

CREATE TABLE notification_outbox (
    id INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL REFERENCES sessions(session_id),
    event_sequence INTEGER NOT NULL,
    kind TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'pending',
    attempts INTEGER NOT NULL DEFAULT 0,
    next_attempt_ms INTEGER NOT NULL,
    UNIQUE(session_id, event_sequence, kind)
);
CREATE INDEX outbox_due ON notification_outbox(next_attempt_ms, id) WHERE state = 'pending';
