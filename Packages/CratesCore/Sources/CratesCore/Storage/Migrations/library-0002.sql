ALTER TABLE roots ADD COLUMN last_scanned_at INTEGER;
CREATE INDEX files_by_status ON files(status);
CREATE INDEX files_by_name ON files(name COLLATE NOCASE, id);
CREATE INDEX files_by_size ON files(size, id);
