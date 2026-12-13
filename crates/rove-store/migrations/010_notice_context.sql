ALTER TABLE workbench_notifications ADD COLUMN provider TEXT;
ALTER TABLE workbench_notifications ADD COLUMN workspace_name TEXT;
ALTER TABLE push_targets ADD COLUMN preview INTEGER NOT NULL DEFAULT 0;
CREATE TRIGGER defer_finished_push AFTER INSERT ON push_jobs
WHEN (SELECT status FROM workbench_notifications WHERE id=NEW.id) IN ('completed','failed','interrupted','stopped')
BEGIN
    UPDATE push_jobs SET next_ms=NEW.next_ms+2000 WHERE id=NEW.id AND device=NEW.device;
END;
PRAGMA user_version = 10;
