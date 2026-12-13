PRAGMA user_version = 8;

CREATE TABLE notice_routes (
    id TEXT PRIMARY KEY REFERENCES workbench_notifications(id) ON DELETE CASCADE,
    route TEXT NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(16)))),
    history_generation TEXT, request_id TEXT, turn_id TEXT
);
CREATE TABLE push_targets (
    device TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
    fingerprint TEXT NOT NULL UNIQUE,
    ciphertext BLOB NOT NULL
);
CREATE TABLE push_jobs (
    id TEXT NOT NULL REFERENCES notice_routes(id) ON DELETE CASCADE,
    device TEXT NOT NULL REFERENCES push_targets(device) ON DELETE CASCADE,
    state TEXT NOT NULL DEFAULT 'pending',
    attempts INTEGER NOT NULL DEFAULT 0,
    next_ms INTEGER NOT NULL,
    expires_ms INTEGER NOT NULL,
    last_error TEXT,
    PRIMARY KEY (id,device)
);
CREATE INDEX push_jobs_due ON push_jobs(state,next_ms,id,device);
CREATE INDEX push_jobs_device ON push_jobs(device);
CREATE TRIGGER revoke_push AFTER UPDATE OF revoked_at_ms ON devices
WHEN NEW.revoked_at_ms IS NOT NULL BEGIN
    DELETE FROM push_targets WHERE device=NEW.id;
END;
CREATE TRIGGER queue_push AFTER INSERT ON notification_deliveries BEGIN
    INSERT OR IGNORE INTO notice_routes(id) VALUES(NEW.id);
    INSERT INTO push_jobs(id,device,next_ms,expires_ms)
        SELECT NEW.id,device,NEW.next_attempt_ms,NEW.expires_at_ms FROM push_targets;
END;
