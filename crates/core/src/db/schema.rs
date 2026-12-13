//! Schema migrations. Append only: never edit a migration that has shipped.
//! See docs/ARCHITECTURE.md §2.4 for the design rationale.

/// `app.db`: the registry of libraries and app-wide preferences.
pub const APP_MIGRATIONS: &[&str] = &[r#"
CREATE TABLE libraries (
    id             TEXT PRIMARY KEY,          -- UUID, also the folder name
    name           TEXT NOT NULL,
    created_at     INTEGER NOT NULL,          -- unix ms
    last_opened_at INTEGER
);
CREATE TABLE prefs (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"#];

/// `library.db`: one per library.
pub const LIBRARY_MIGRATIONS: &[&str] = &[r#"
-- Volumes & roots ------------------------------------------------------------
CREATE TABLE volumes (
    id              INTEGER PRIMARY KEY,
    uuid            TEXT UNIQUE NOT NULL,
    label           TEXT,
    last_mount_path TEXT,
    is_removable    INTEGER NOT NULL DEFAULT 0,
    last_seen_at    INTEGER
);
CREATE TABLE roots (
    id           INTEGER PRIMARY KEY,
    volume_id    INTEGER REFERENCES volumes(id),
    rel_path     TEXT NOT NULL,
    display_name TEXT,
    bookmark     BLOB,
    ignore_rules TEXT,
    status       TEXT NOT NULL DEFAULT 'online'
                 CHECK (status IN ('online', 'offline', 'missing')),
    added_at     INTEGER NOT NULL
);

-- Files ----------------------------------------------------------------------
CREATE TABLE files (
    id          INTEGER PRIMARY KEY,
    root_id     INTEGER NOT NULL REFERENCES roots(id) ON DELETE CASCADE,
    rel_path    TEXT NOT NULL,
    name        TEXT NOT NULL,
    ext         TEXT,
    kind        TEXT,
    uti         TEXT,
    size        INTEGER,
    mtime       INTEGER,
    btime       INTEGER,
    fs_file_id  INTEGER,
    quick_hash  BLOB,
    full_hash   BLOB,
    width       INTEGER,
    height      INTEGER,
    duration_ms INTEGER,
    status      TEXT NOT NULL DEFAULT 'ok'
                CHECK (status IN ('ok', 'missing', 'offline', 'ignored')),
    added_at    INTEGER NOT NULL,
    indexed_at  INTEGER,
    rating      INTEGER CHECK (rating BETWEEN 0 AND 5),
    note        TEXT,
    UNIQUE (root_id, rel_path)
);
CREATE INDEX files_identity  ON files(fs_file_id);
CREATE INDEX files_quick     ON files(quick_hash);
CREATE INDEX files_by_mtime  ON files(mtime, id);
CREATE INDEX files_by_added  ON files(added_at, id);
CREATE INDEX files_by_kind   ON files(kind);

-- Tags (DAG + closure) ----------------------------------------------------------
CREATE TABLE tags (
    id                 INTEGER PRIMARY KEY,
    name               TEXT NOT NULL,
    short_name         TEXT,
    color              TEXT,
    icon               TEXT,
    is_category        INTEGER NOT NULL DEFAULT 0,
    is_hidden          INTEGER NOT NULL DEFAULT 0,
    disambig_parent_id INTEGER REFERENCES tags(id) ON DELETE SET NULL,
    sort_order         REAL,
    created_at         INTEGER NOT NULL
);
CREATE TABLE tag_aliases (
    tag_id INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    alias  TEXT NOT NULL,
    PRIMARY KEY (tag_id, alias)
) WITHOUT ROWID;
CREATE TABLE tag_edges (
    parent_id INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    child_id  INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    PRIMARY KEY (parent_id, child_id),
    CHECK (parent_id <> child_id)
) WITHOUT ROWID;
-- Every (ancestor, descendant) pair including self at depth 0.
CREATE TABLE tag_closure (
    ancestor_id   INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    descendant_id INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    depth         INTEGER NOT NULL,
    PRIMARY KEY (ancestor_id, descendant_id)
) WITHOUT ROWID;
CREATE INDEX tag_closure_by_desc ON tag_closure(descendant_id, ancestor_id);
CREATE TABLE file_tags (
    file_id  INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    tag_id   INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    added_at INTEGER NOT NULL,
    PRIMARY KEY (file_id, tag_id)
) WITHOUT ROWID;
CREATE INDEX file_tags_by_tag ON file_tags(tag_id, file_id);

-- Custom metadata -------------------------------------------------------------
CREATE TABLE field_defs (
    id      INTEGER PRIMARY KEY,
    name    TEXT UNIQUE NOT NULL,
    type    TEXT NOT NULL CHECK (type IN
            ('text','longtext','number','date','bool','url','rating','select','multiselect')),
    options TEXT
);
CREATE TABLE field_values (
    id       INTEGER PRIMARY KEY,
    file_id  INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    field_id INTEGER NOT NULL REFERENCES field_defs(id) ON DELETE CASCADE,
    v_text   TEXT,
    v_num    REAL,
    v_date   INTEGER,
    position INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX field_values_by_file ON field_values(file_id, field_id);
CREATE INDEX field_values_num     ON field_values(field_id, v_num);
CREATE INDEX field_values_date    ON field_values(field_id, v_date);
CREATE INDEX field_values_text    ON field_values(field_id, v_text);

-- Collections -----------------------------------------------------------------
CREATE TABLE collections (
    id        INTEGER PRIMARY KEY,
    name      TEXT NOT NULL,
    parent_id INTEGER REFERENCES collections(id) ON DELETE CASCADE,
    kind      TEXT NOT NULL CHECK (kind IN ('manual', 'smart', 'folder')),
    query     TEXT,
    sort      TEXT,
    icon      TEXT,
    color     TEXT,
    position  REAL
);
CREATE TABLE collection_items (
    collection_id INTEGER NOT NULL REFERENCES collections(id) ON DELETE CASCADE,
    file_id       INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    position      REAL,
    PRIMARY KEY (collection_id, file_id)
) WITHOUT ROWID;

-- Full-text (rowid = files.id) --------------------------------------------------
CREATE VIRTUAL TABLE fts_names USING fts5(
    name, rel_path, content='', contentless_delete=1, tokenize='trigram'
);
CREATE VIRTUAL TABLE fts_content USING fts5(
    fields, body, content='', contentless_delete=1,
    tokenize='unicode61 remove_diacritics 2'
);

-- Thumbnails, sidecars, audit ---------------------------------------------------
CREATE TABLE thumbs (
    file_id    INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    size_class INTEGER NOT NULL,
    cache_key  TEXT NOT NULL,
    bytes      INTEGER,
    last_used  INTEGER,
    state      TEXT NOT NULL CHECK (state IN ('ready', 'failed')),
    generator  TEXT,
    PRIMARY KEY (file_id, size_class)
) WITHOUT ROWID;
CREATE TABLE sidecar_settings (
    root_id      INTEGER PRIMARY KEY REFERENCES roots(id) ON DELETE CASCADE,
    mode         TEXT NOT NULL DEFAULT 'off' CHECK (mode IN ('off', 'export_folder', 'beside_file')),
    export_path  TEXT,
    granted_at   INTEGER            -- explicit user permission for 'beside_file'
);
CREATE TABLE file_op_log (
    id      INTEGER PRIMARY KEY,
    at      INTEGER NOT NULL,
    op      TEXT NOT NULL,
    payload TEXT NOT NULL,
    undo    TEXT
);
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"#,
    // v2 (M1): scan bookkeeping.
    r#"
ALTER TABLE roots ADD COLUMN last_scanned_at INTEGER;
CREATE INDEX files_by_status ON files(status);
CREATE INDEX files_by_name ON files(name COLLATE NOCASE, id);
CREATE INDEX files_by_size ON files(size, id);
"#,
];
