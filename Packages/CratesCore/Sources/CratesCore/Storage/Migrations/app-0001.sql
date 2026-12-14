CREATE TABLE libraries (
    id             TEXT PRIMARY KEY,          -- UUID, also the folder name
    name           TEXT NOT NULL,
    created_at     INTEGER NOT NULL,          -- unix ms
    last_opened_at INTEGER
);
CREATE TABLE prefs (key TEXT PRIMARY KEY, value TEXT NOT NULL);
