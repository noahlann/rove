ALTER TABLE workbench_notifications ADD COLUMN result_title TEXT;
ALTER TABLE workbench_notifications ADD COLUMN summary TEXT;
CREATE TABLE notice_answers (
  id TEXT PRIMARY KEY REFERENCES workbench_notifications(id) ON DELETE CASCADE,
  answer TEXT NOT NULL CHECK(length(CAST(answer AS BLOB)) <= 262144),
  truncated INTEGER NOT NULL
) WITHOUT ROWID;
PRAGMA user_version = 9;
