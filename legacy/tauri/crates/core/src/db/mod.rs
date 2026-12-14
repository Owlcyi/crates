//! SQLite plumbing: connection setup and a minimal, ordered migration runner
//! keyed on `PRAGMA user_version`.

mod schema;

use std::path::Path;

use rusqlite::Connection;

use crate::{Error, Result};

pub use schema::{APP_MIGRATIONS, LIBRARY_MIGRATIONS};

/// Open (or create) a database with the pragmas every connection needs.
pub fn open(path: &Path) -> Result<Connection> {
    let conn = Connection::open(path)?;
    conn.execute_batch(
        "PRAGMA journal_mode = WAL;
         PRAGMA synchronous = NORMAL;
         PRAGMA foreign_keys = ON;
         PRAGMA busy_timeout = 5000;
         PRAGMA temp_store = MEMORY;",
    )?;
    Ok(conn)
}

/// Apply every migration whose index is >= the stored `user_version`,
/// each in its own transaction. Refuses to open databases from a newer app.
pub fn migrate(conn: &mut Connection, migrations: &[&str]) -> Result<()> {
    let supported = migrations.len() as i64;
    let current: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if current > supported {
        return Err(Error::SchemaTooNew { found: current, supported });
    }
    for (i, sql) in migrations.iter().enumerate().skip(current as usize) {
        let tx = conn.transaction()?;
        tx.execute_batch(sql)?;
        // user_version can't be bound as a parameter; the value is our own integer.
        tx.execute_batch(&format!("PRAGMA user_version = {}", i + 1))?;
        tx.commit()?;
        tracing::info!(version = i + 1, "applied migration");
    }
    Ok(())
}
