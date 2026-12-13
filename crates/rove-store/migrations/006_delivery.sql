PRAGMA user_version = 6;
CREATE TABLE notification_deliveries (
    id TEXT PRIMARY KEY,
    state TEXT NOT NULL DEFAULT 'pending',
    attempts INTEGER NOT NULL DEFAULT 0,
    next_attempt_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL,
    last_status INTEGER,
    last_error TEXT,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX delivery_due ON notification_deliveries(state,next_attempt_ms,id);
CREATE INDEX delivery_expiry ON notification_deliveries(expires_at_ms,id);
