//! The app-level registry of libraries (`app.db`) and library lifecycle.
//!
//! On-disk layout (see ARCHITECTURE.md §2.3):
//! ```text
//! <data_dir>/app.db
//! <data_dir>/libraries/<uuid>/library.db
//! <data_dir>/libraries/<uuid>/thumbs/
//! ```

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use rusqlite::{params, Connection, OpenFlags, OptionalExtension};

use crate::db;
use crate::model::LibrarySummary;
use crate::now_ms;
use crate::{Error, Result};

const MAX_NAME_LEN: usize = 120;

pub struct AppStore {
    data_dir: PathBuf,
    conn: Mutex<Connection>,
}

impl AppStore {
    /// Open the registry in `data_dir`, creating it on first launch.
    pub fn open(data_dir: impl Into<PathBuf>) -> Result<Self> {
        let data_dir = data_dir.into();
        std::fs::create_dir_all(data_dir.join("libraries"))?;
        let mut conn = db::open(&data_dir.join("app.db"))?;
        db::migrate(&mut conn, db::APP_MIGRATIONS)?;
        Ok(Self { data_dir, conn: Mutex::new(conn) })
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    pub fn library_db_path(&self, id: &str) -> Result<PathBuf> {
        Ok(self.library_dir(id)?.join("library.db"))
    }

    pub fn library_dir(&self, id: &str) -> Result<PathBuf> {
        // Ids are UUIDs we generated; reject anything else so an id can never escape the folder.
        uuid::Uuid::parse_str(id).map_err(|_| Error::Invalid(format!("bad library id: {id}")))?;
        Ok(self.data_dir.join("libraries").join(id))
    }

    pub fn list_libraries(&self) -> Result<Vec<LibrarySummary>> {
        let rows: Vec<(String, String, i64, Option<i64>)> = {
            let conn = self.conn.lock().expect("app db lock poisoned");
            let mut stmt = conn.prepare(
                "SELECT id, name, created_at, last_opened_at FROM libraries
                 ORDER BY COALESCE(last_opened_at, created_at) DESC",
            )?;
            let rows = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect::<rusqlite::Result<_>>()?;
            rows
        };
        rows.into_iter()
            .map(|(id, name, created_at, last_opened_at)| {
                let (file_count, tag_count) = self.counts(&id).unwrap_or((0, 0));
                Ok(LibrarySummary { id, name, created_at, last_opened_at, file_count, tag_count })
            })
            .collect()
    }

    pub fn create_library(&self, name: &str) -> Result<LibrarySummary> {
        let name = validate_name(name)?;
        let id = uuid::Uuid::new_v4().to_string();
        let dir = self.library_dir(&id)?;
        let created_at = now_ms();

        let init = || -> Result<()> {
            std::fs::create_dir_all(dir.join("thumbs"))?;
            let mut lib = db::open(&dir.join("library.db"))?;
            db::migrate(&mut lib, db::LIBRARY_MIGRATIONS)?;
            lib.execute(
                "INSERT INTO meta(key, value) VALUES ('library_id', ?1), ('created_at', ?2)",
                params![id, created_at.to_string()],
            )?;
            let conn = self.conn.lock().expect("app db lock poisoned");
            conn.execute(
                "INSERT INTO libraries(id, name, created_at) VALUES (?1, ?2, ?3)",
                params![id, name, created_at],
            )?;
            Ok(())
        };

        if let Err(e) = init() {
            // Only ever removes the folder we just created inside our own data dir.
            let _ = std::fs::remove_dir_all(&dir);
            return Err(e);
        }
        Ok(LibrarySummary {
            id,
            name,
            created_at,
            last_opened_at: None,
            file_count: 0,
            tag_count: 0,
        })
    }

    /// Mark a library as opened (for "recent" ordering) and make sure its schema is current.
    pub fn open_library(&self, id: &str) -> Result<LibrarySummary> {
        let dir = self.library_dir(id)?;
        let (name, created_at): (String, i64) = {
            let conn = self.conn.lock().expect("app db lock poisoned");
            conn.query_row(
                "SELECT name, created_at FROM libraries WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
            .ok_or_else(|| Error::LibraryNotFound(id.to_owned()))?
        };
        let mut lib = db::open(&dir.join("library.db"))?;
        db::migrate(&mut lib, db::LIBRARY_MIGRATIONS)?;
        drop(lib);

        let opened = now_ms();
        self.conn
            .lock()
            .expect("app db lock poisoned")
            .execute("UPDATE libraries SET last_opened_at = ?1 WHERE id = ?2", params![opened, id])?;
        let (file_count, tag_count) = self.counts(id)?;
        Ok(LibrarySummary {
            id: id.to_owned(),
            name,
            created_at,
            last_opened_at: Some(opened),
            file_count,
            tag_count,
        })
    }

    pub fn rename_library(&self, id: &str, name: &str) -> Result<()> {
        let name = validate_name(name)?;
        let changed = self
            .conn
            .lock()
            .expect("app db lock poisoned")
            .execute("UPDATE libraries SET name = ?1 WHERE id = ?2", params![name, id])?;
        if changed == 0 {
            return Err(Error::LibraryNotFound(id.to_owned()));
        }
        Ok(())
    }

    fn counts(&self, id: &str) -> Result<(i64, i64)> {
        let path = self.library_dir(id)?.join("library.db");
        let conn = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let files = conn.query_row("SELECT COUNT(*) FROM files", [], |r| r.get(0))?;
        let tags = conn.query_row("SELECT COUNT(*) FROM tags", [], |r| r.get(0))?;
        Ok((files, tags))
    }
}

fn validate_name(name: &str) -> Result<String> {
    let name = name.trim();
    if name.is_empty() {
        return Err(Error::Invalid("library name can't be empty".into()));
    }
    if name.chars().count() > MAX_NAME_LEN {
        return Err(Error::Invalid(format!("library name is longer than {MAX_NAME_LEN} characters")));
    }
    Ok(name.to_owned())
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn create_list_open_rename() {
        let tmp = tempfile::tempdir().unwrap();
        let store = AppStore::open(tmp.path()).unwrap();
        assert!(store.list_libraries().unwrap().is_empty());

        let lib = store.create_library("  Photos  ").unwrap();
        assert_eq!(lib.name, "Photos");
        assert!(tmp.path().join("libraries").join(&lib.id).join("library.db").exists());

        let opened = store.open_library(&lib.id).unwrap();
        assert!(opened.last_opened_at.is_some());

        store.rename_library(&lib.id, "Archive").unwrap();
        let all = store.list_libraries().unwrap();
        assert_eq!(all.len(), 1);
        assert_eq!(all[0].name, "Archive");
    }

    #[test]
    fn rejects_bad_input() {
        let tmp = tempfile::tempdir().unwrap();
        let store = AppStore::open(tmp.path()).unwrap();
        assert!(store.create_library("   ").is_err());
        assert!(store.open_library("../../etc").is_err());
        assert!(matches!(
            store.open_library(&uuid::Uuid::new_v4().to_string()),
            Err(Error::LibraryNotFound(_))
        ));
    }

    #[test]
    fn migrations_are_idempotent_and_reopen() {
        let tmp = tempfile::tempdir().unwrap();
        let id = AppStore::open(tmp.path()).unwrap().create_library("A").unwrap().id;
        // Reopening the registry and library re-runs migrate() as a no-op.
        let store = AppStore::open(tmp.path()).unwrap();
        store.open_library(&id).unwrap();
    }

    #[test]
    fn schema_supports_closure_and_trigram_search() {
        let tmp = tempfile::tempdir().unwrap();
        let mut c = db::open(&tmp.path().join("t.db")).unwrap();
        db::migrate(&mut c, db::LIBRARY_MIGRATIONS).unwrap();
        c.execute_batch(
            "INSERT INTO fts_names(rowid, name, rel_path) VALUES (1, 'holiday-beach.jpg', 'trips/2024');",
        )
        .unwrap();
        let hit: i64 = c
            .query_row("SELECT rowid FROM fts_names WHERE fts_names MATCH 'beach'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(hit, 1);
        // Tag edges reject self-loops.
        c.execute_batch("INSERT INTO tags(id, name, created_at) VALUES (1, 'a', 0);").unwrap();
        assert!(c.execute_batch("INSERT INTO tag_edges VALUES (1, 1);").is_err());
    }
}
