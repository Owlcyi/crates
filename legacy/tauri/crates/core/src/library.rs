//! One library: its folders (roots), stats and paged file queries.
//! Scanning lives in `scan.rs`. Each method opens its own connection, so the
//! type is cheap to share and SQLite's WAL lets reads run during a scan.

use std::path::{Path, PathBuf};

use rusqlite::types::Value;
use rusqlite::{params, params_from_iter, Connection, OpenFlags, OptionalExtension};

use crate::model::{FilePage, FileQuery, FileRow, LibraryStats, RootInfo, SortKey, Source};
use crate::volumes::VolumeInfo;
use crate::{db, now_ms, Error, Result};

const RECENT_DAYS: i64 = 30;
const MAX_PAGE: i64 = 2_000;

#[derive(Debug, Clone)]
pub struct Library {
    db_path: PathBuf,
}

impl Library {
    /// Open an existing library database, applying pending migrations.
    pub fn open(db_path: impl Into<PathBuf>) -> Result<Self> {
        let db_path = db_path.into();
        let mut conn = db::open(&db_path)?;
        db::migrate(&mut conn, db::LIBRARY_MIGRATIONS)?;
        Ok(Self { db_path })
    }

    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    pub(crate) fn write_conn(&self) -> Result<Connection> {
        db::open(&self.db_path)
    }

    fn read_conn(&self) -> Result<Connection> {
        let conn = Connection::open_with_flags(
            &self.db_path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        Ok(conn)
    }

    // ---------------------------------------------------------------- roots

    /// Add folders to the library. Rejects non-directories, duplicates, and
    /// folders nested inside (or containing) an existing root on the same volume.
    pub fn add_roots(&self, paths: &[PathBuf]) -> Result<Vec<RootInfo>> {
        let mut conn = self.write_conn()?;
        let mut added_ids = Vec::new();
        for path in paths {
            let abs = path
                .canonicalize()
                .map_err(|e| Error::Invalid(format!("can't open {}: {e}", path.display())))?;
            if !abs.is_dir() {
                return Err(Error::Invalid(format!("{} is not a folder", abs.display())));
            }
            let (vol, rel) = VolumeInfo::split(&abs)?;
            let rel_str = path_str(&rel)?;

            let tx = conn.transaction()?;
            tx.execute(
                "INSERT INTO volumes(uuid, label, last_mount_path, is_removable, last_seen_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(uuid) DO UPDATE SET label = excluded.label,
                   last_mount_path = excluded.last_mount_path, last_seen_at = excluded.last_seen_at",
                params![vol.uuid, vol.label, path_str(&vol.mount_path)?, vol.is_removable, now_ms()],
            )?;
            let volume_id: i64 =
                tx.query_row("SELECT id FROM volumes WHERE uuid = ?1", [&vol.uuid], |r| r.get(0))?;

            let overlapping: Option<String> = {
                let mut stmt = tx.prepare("SELECT rel_path FROM roots WHERE volume_id = ?1")?;
                let existing = stmt.query_map([volume_id], |r| r.get::<_, String>(0))?;
                let mut hit = None;
                for other in existing {
                    let other = other?;
                    let (a, b) = (Path::new(&other), Path::new(&rel_str));
                    if a.starts_with(b) || b.starts_with(a) {
                        hit = Some(other);
                        break;
                    }
                }
                hit
            };
            if let Some(other) = overlapping {
                let what = if other == rel_str { "is already in this library" } else { "overlaps a folder already in this library" };
                return Err(Error::Invalid(format!("{} {what}", abs.display())));
            }

            let name = abs.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| vol.label.clone());
            tx.execute(
                "INSERT INTO roots(volume_id, rel_path, display_name, status, added_at)
                 VALUES (?1, ?2, ?3, 'online', ?4)",
                params![volume_id, rel_str, name, now_ms()],
            )?;
            added_ids.push(tx.last_insert_rowid());
            tx.commit()?;
        }
        let all = self.roots()?;
        Ok(all.into_iter().filter(|r| added_ids.contains(&r.id)).collect())
    }

    /// Remove a folder and its records from the library. Files on disk are not touched.
    pub fn remove_root(&self, root_id: i64) -> Result<()> {
        let mut conn = self.write_conn()?;
        let thumb_keys: Vec<String> = conn
            .prepare("SELECT t.cache_key FROM thumbs t JOIN files f ON f.id = t.file_id WHERE f.root_id = ?1")?
            .query_map([root_id], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let tx = conn.transaction()?;
        // FTS tables have no foreign keys: clear them first.
        tx.execute("DELETE FROM fts_names WHERE rowid IN (SELECT id FROM files WHERE root_id = ?1)", [root_id])?;
        tx.execute("DELETE FROM fts_content WHERE rowid IN (SELECT id FROM files WHERE root_id = ?1)", [root_id])?;
        let n = tx.execute("DELETE FROM roots WHERE id = ?1", [root_id])?;
        if n == 0 {
            return Err(Error::Invalid(format!("no folder with id {root_id}")));
        }
        tx.commit()?;
        // Cached thumbnails are our own files in the library folder, not user files.
        crate::thumbs::Thumbs::new(&self.db_path)?.remove_keys(&thumb_keys);
        Ok(())
    }

    pub fn roots(&self) -> Result<Vec<RootInfo>> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT r.id, r.display_name, r.rel_path, r.status, r.last_scanned_at,
                    v.last_mount_path, v.label, v.is_removable,
                    (SELECT COUNT(*) FROM files f WHERE f.root_id = r.id AND f.status <> 'ignored')
             FROM roots r LEFT JOIN volumes v ON v.id = r.volume_id
             ORDER BY r.display_name COLLATE NOCASE",
        )?;
        let rows = stmt
            .query_map([], |r| {
                let rel: String = r.get(2)?;
                let mount: Option<String> = r.get(5)?;
                let path = Path::new(mount.as_deref().unwrap_or("/")).join(&rel);
                Ok(RootInfo {
                    id: r.get(0)?,
                    name: r.get::<_, Option<String>>(1)?.unwrap_or_else(|| rel.clone()),
                    path: path.to_string_lossy().into_owned(),
                    status: r.get(3)?,
                    last_scanned_at: r.get(4)?,
                    volume_label: r.get(6)?,
                    is_removable: r.get::<_, Option<bool>>(7)?.unwrap_or(false),
                    file_count: r.get(8)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    // ---------------------------------------------------------------- stats

    pub fn stats(&self) -> Result<LibraryStats> {
        let conn = self.read_conn()?;
        let mut stats = LibraryStats::default();
        (stats.total, stats.missing, stats.untagged) = conn.query_row(
            "SELECT COUNT(*),
                    COALESCE(SUM(status IN ('missing', 'offline')), 0),
                    COALESCE(SUM(NOT EXISTS (SELECT 1 FROM file_tags t WHERE t.file_id = files.id)), 0)
             FROM files WHERE status <> 'ignored'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;
        let mut stmt = conn.prepare(
            "SELECT COALESCE(kind, 'other'), COUNT(*) FROM files WHERE status <> 'ignored' GROUP BY 1",
        )?;
        for row in stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))? {
            let (k, n) = row?;
            stats.by_kind.insert(k, n);
        }
        drop(stmt);
        drop(conn);
        stats.roots = self.roots()?;
        Ok(stats)
    }

    // ---------------------------------------------------------------- query

    /// One page of files. A stand-in for the full query engine (M4): same
    /// paging contract, simpler predicates.
    pub fn list_files(&self, q: &FileQuery) -> Result<FilePage> {
        let conn = self.read_conn()?;
        let mut wh: Vec<String> = vec!["f.status <> 'ignored'".into()];
        let mut args: Vec<Value> = Vec::new();

        match &q.source {
            Source::All => {}
            Source::Recent => {
                wh.push("f.added_at >= ?".into());
                args.push(Value::Integer(now_ms() - RECENT_DAYS * 86_400_000));
            }
            Source::Untagged => wh.push("NOT EXISTS (SELECT 1 FROM file_tags t WHERE t.file_id = f.id)".into()),
            Source::Missing => wh.push("f.status IN ('missing', 'offline')".into()),
            Source::Kind { kind } => {
                wh.push("f.kind = ?".into());
                args.push(Value::Text(kind.clone()));
            }
            Source::Root { id } => {
                wh.push("f.root_id = ?".into());
                args.push(Value::Integer(*id));
            }
            Source::Tag { id } => {
                wh.push(
                    "f.id IN (SELECT ft.file_id FROM file_tags ft JOIN tag_closure c
                              ON c.descendant_id = ft.tag_id WHERE c.ancestor_id = ?)"
                        .into(),
                );
                args.push(Value::Integer(*id));
            }
            Source::Collection { id } => {
                wh.push("f.id IN (SELECT file_id FROM collection_items WHERE collection_id = ?)".into());
                args.push(Value::Integer(*id));
            }
        }

        for term in q.text.split_whitespace().take(16) {
            if term.chars().count() >= 3 {
                // Trigram FTS: substring match on name or path, served by the index.
                wh.push("f.id IN (SELECT rowid FROM fts_names WHERE fts_names MATCH ?)".into());
                args.push(Value::Text(format!("\"{}\"", term.replace('"', "\"\""))));
            } else {
                wh.push("(f.name LIKE ? ESCAPE '\\' OR f.ext = ?)".into());
                let esc = term.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
                args.push(Value::Text(format!("%{esc}%")));
                args.push(Value::Text(term.to_lowercase()));
            }
        }

        let where_sql = wh.join(" AND ");
        let total: i64 = conn.query_row(
            &format!("SELECT COUNT(*) FROM files f WHERE {where_sql}"),
            params_from_iter(args.iter()),
            |r| r.get(0),
        )?;

        let dir = if q.ascending { "ASC" } else { "DESC" };
        let order = match q.sort {
            SortKey::Name => format!("f.name COLLATE NOCASE {dir}, f.id {dir}"),
            SortKey::Mtime => format!("f.mtime {dir}, f.id {dir}"),
            SortKey::AddedAt => format!("f.added_at {dir}, f.id {dir}"),
            SortKey::Size => format!("f.size {dir}, f.id {dir}"),
            SortKey::Kind => format!("f.kind {dir}, f.name COLLATE NOCASE {dir}, f.id {dir}"),
        };
        let limit = q.limit.clamp(1, MAX_PAGE);
        let offset = q.offset.max(0);
        args.push(Value::Integer(limit));
        args.push(Value::Integer(offset));

        let sql = format!(
            "SELECT f.id, f.root_id, f.name, COALESCE(f.ext, ''), COALESCE(f.kind, 'other'), f.rel_path,
                    COALESCE(f.size, 0), COALESCE(f.mtime, 0), f.added_at, f.width, f.height,
                    f.duration_ms, COALESCE(f.rating, 0), f.status,
                    (SELECT group_concat(tag_id) FROM file_tags t WHERE t.file_id = f.id)
             FROM files f WHERE {where_sql} ORDER BY {order} LIMIT ? OFFSET ?"
        );

        let bases = self.root_bases(&conn)?;
        let mut stmt = conn.prepare(&sql)?;
        let items = stmt
            .query_map(params_from_iter(args.iter()), |r| {
                let root_id: i64 = r.get(1)?;
                let rel: String = r.get(5)?;
                let path = match bases.iter().find(|(id, _)| *id == root_id) {
                    Some((_, base)) => base.join(&rel).to_string_lossy().into_owned(),
                    None => rel,
                };
                let tags: Option<String> = r.get(14)?;
                Ok(FileRow {
                    id: r.get(0)?,
                    root_id,
                    name: r.get(2)?,
                    ext: r.get(3)?,
                    kind: r.get(4)?,
                    path,
                    size: r.get(6)?,
                    mtime: r.get(7)?,
                    added_at: r.get(8)?,
                    width: r.get(9)?,
                    height: r.get(10)?,
                    duration_ms: r.get(11)?,
                    rating: r.get(12)?,
                    status: r.get(13)?,
                    tag_ids: tags
                        .map(|s| s.split(',').filter_map(|t| t.parse().ok()).collect())
                        .unwrap_or_default(),
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(FilePage { total, offset, items })
    }

    fn root_bases(&self, conn: &Connection) -> Result<Vec<(i64, PathBuf)>> {
        let mut stmt = conn.prepare(
            "SELECT r.id, COALESCE(v.last_mount_path, '/'), r.rel_path
             FROM roots r LEFT JOIN volumes v ON v.id = r.volume_id",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok((r.get::<_, i64>(0)?, Path::new(&r.get::<_, String>(1)?).join(r.get::<_, String>(2)?)))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub(crate) fn root_location(&self, conn: &Connection, root_id: i64) -> Result<(String, Option<String>, String)> {
        conn.query_row(
            "SELECT v.uuid, v.last_mount_path, r.rel_path FROM roots r JOIN volumes v ON v.id = r.volume_id
             WHERE r.id = ?1",
            [root_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?
        .ok_or_else(|| Error::Invalid(format!("no folder with id {root_id}")))
    }
}

pub(crate) fn path_str(p: &Path) -> Result<String> {
    p.to_str()
        .map(str::to_owned)
        .ok_or_else(|| Error::Invalid(format!("path is not valid UTF-8: {}", p.display())))
}
