//! Folder scanning and reconciliation (ARCHITECTURE.md §2.5–2.6).
//!
//! Read-only with respect to user files: only directory entries and metadata
//! (`lstat`) are read. Pipeline:
//!
//! 1. resolve the root via its volume UUID (offline drive → mark offline, stop)
//! 2. parallel walk → channel → single consumer that diffs against the DB
//! 3. unseen entries become relink candidates for the new paths:
//!    file id → (name, size, mtime) → (size, mtime); unique 1:1 matches only
//! 4. insert remaining new files in batches; mark the rest missing
//!
//! A cancelled scan never marks anything missing.

use std::collections::{HashMap, HashSet};
use std::hash::Hash;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use ignore::{WalkBuilder, WalkState};
use rusqlite::{params, Connection, Transaction};

use crate::kinds::{ext_of, is_package_ext, kind_for_ext};
use crate::library::{path_str, Library};
use crate::model::{ScanPhase, ScanProgress};
use crate::{now_ms, volumes, Result};

const BATCH: usize = 2_000;
const PROGRESS_EVERY: Duration = Duration::from_millis(120);
/// Size+mtime alone is only trusted for files big enough to be distinctive.
const MIN_SIZE_FOR_STAT_MATCH: i64 = 4_096;
/// Names that are never library content.
const JUNK: &[&str] = &[".DS_Store", ".localized", "Icon\r", "desktop.ini", "Thumbs.db", "$RECYCLE.BIN"];

#[derive(Debug, Clone)]
struct Seen {
    rel: String,
    name: String,
    size: i64,
    mtime: i64,
    btime: Option<i64>,
    file_id: i64,
}

#[derive(Debug)]
struct Existing {
    id: i64,
    name: String,
    size: Option<i64>,
    mtime: Option<i64>,
    file_id: Option<i64>,
    status: String,
    seen: bool,
}

impl Library {
    /// Scan one root and bring the database in line with the disk.
    /// `on_progress` is called at most every ~120 ms and once at the end.
    pub fn scan_root(
        &self,
        root_id: i64,
        cancel: &AtomicBool,
        on_progress: &mut dyn FnMut(&ScanProgress),
    ) -> Result<ScanProgress> {
        let started = Instant::now();
        let mut p = ScanProgress {
            root_id,
            phase: ScanPhase::Walking,
            scanned: 0,
            added: 0,
            updated: 0,
            relinked: 0,
            missing: 0,
            errors: 0,
            elapsed_ms: 0,
        };
        let mut conn = self.write_conn()?;

        // 1. Where is this root right now?
        let (uuid, last_mount, rel) = self.root_location(&conn, root_id)?;
        let Some((abs, vol)) = volumes::resolve(&uuid, last_mount.as_deref().map(Path::new), Path::new(&rel)) else {
            let tx = conn.transaction()?;
            tx.execute("UPDATE roots SET status = 'offline' WHERE id = ?1", [root_id])?;
            tx.execute("UPDATE files SET status = 'offline' WHERE root_id = ?1 AND status = 'ok'", [root_id])?;
            tx.commit()?;
            p.phase = ScanPhase::Offline;
            on_progress(&p);
            return Ok(p);
        };
        conn.execute(
            "UPDATE volumes SET last_mount_path = ?1, label = ?2, last_seen_at = ?3 WHERE uuid = ?4",
            params![path_str(&vol.mount_path)?, vol.label, now_ms(), uuid],
        )?;
        conn.execute("UPDATE roots SET status = 'online' WHERE id = ?1", [root_id])?;
        tracing::info!(root_id, path = %abs.display(), "scan started");

        // 2. Snapshot of what the DB believes.
        let mut existing: HashMap<String, Existing> = HashMap::new();
        {
            let mut stmt = conn.prepare(
                "SELECT id, rel_path, name, size, mtime, fs_file_id, status FROM files WHERE root_id = ?1",
            )?;
            let rows = stmt.query_map([root_id], |r| {
                Ok((
                    r.get::<_, String>(1)?,
                    Existing {
                        id: r.get(0)?,
                        name: r.get(2)?,
                        size: r.get(3)?,
                        mtime: r.get(4)?,
                        file_id: r.get(5)?,
                        status: r.get(6)?,
                        seen: false,
                    },
                ))
            })?;
            for row in rows {
                let (rel, e) = row?;
                existing.insert(rel, e);
            }
        }

        // 3. Walk and diff.
        let mut new_files: Vec<Seen> = Vec::new();
        let mut pending_updates: Vec<(i64, Seen)> = Vec::new();
        let errors = AtomicU64::new(0);
        let mut last_emit = Instant::now();

        std::thread::scope(|scope| -> Result<()> {
            let (tx, rx) = mpsc::sync_channel::<Seen>(8_192);
            let root = abs.clone();
            let errors = &errors;
            scope.spawn(move || walk(&root, tx, cancel, errors));

            for item in rx {
                p.scanned += 1;
                match existing.get_mut(&item.rel) {
                    Some(e) => {
                        e.seen = true;
                        let changed = e.size != Some(item.size)
                            || e.mtime != Some(item.mtime)
                            || e.file_id != Some(item.file_id)
                            || e.status != "ok";
                        if changed {
                            pending_updates.push((e.id, item));
                        }
                    }
                    None => new_files.push(item),
                }
                if pending_updates.len() >= BATCH {
                    p.updated += write_updates(&mut conn, &pending_updates)?;
                    pending_updates.clear();
                }
                if last_emit.elapsed() >= PROGRESS_EVERY {
                    p.errors = errors.load(Ordering::Relaxed);
                    p.elapsed_ms = started.elapsed().as_millis() as u64;
                    on_progress(&p);
                    last_emit = Instant::now();
                }
            }
            Ok(())
        })?;
        p.updated += write_updates(&mut conn, &pending_updates)?;
        p.errors = errors.load(Ordering::Relaxed);

        if cancel.load(Ordering::Relaxed) {
            p.phase = ScanPhase::Cancelled;
            p.elapsed_ms = started.elapsed().as_millis() as u64;
            on_progress(&p);
            tracing::info!(root_id, ?p, "scan cancelled");
            return Ok(p);
        }

        // 4. Relink moved/renamed files, then save the rest.
        p.phase = ScanPhase::Saving;
        on_progress(&p);
        let unseen: Vec<(String, Existing)> = existing.into_iter().filter(|(_, e)| !e.seen).collect();
        let relinks = plan_relinks(&unseen, &new_files);
        if !relinks.is_empty() {
            let tx = conn.transaction()?;
            for &(ui, ni) in &relinks {
                let (_, old) = &unseen[ui];
                let new = &new_files[ni];
                update_row(&tx, old.id, new, true)?;
                tracing::debug!(from = %unseen[ui].0, to = %new.rel, "relinked");
            }
            tx.commit()?;
            p.relinked = relinks.len() as u64;
        }
        let relinked_new: HashSet<usize> = relinks.iter().map(|&(_, n)| n).collect();
        let relinked_old: HashSet<usize> = relinks.iter().map(|&(u, _)| u).collect();

        let to_insert: Vec<&Seen> =
            new_files.iter().enumerate().filter(|(i, _)| !relinked_new.contains(i)).map(|(_, s)| s).collect();
        for chunk in to_insert.chunks(BATCH) {
            let tx = conn.transaction()?;
            {
                let added_at = now_ms();
                let mut ins = tx.prepare_cached(
                    "INSERT INTO files(root_id, rel_path, name, ext, kind, size, mtime, btime, fs_file_id,
                                       status, added_at, indexed_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'ok', ?10, ?10)",
                )?;
                let mut fts = tx.prepare_cached("INSERT INTO fts_names(rowid, name, rel_path) VALUES (?1, ?2, ?3)")?;
                for s in chunk {
                    let ext = ext_of(&s.name);
                    ins.execute(params![
                        root_id, s.rel, s.name, ext, kind_for_ext(&ext), s.size, s.mtime, s.btime, s.file_id, added_at
                    ])?;
                    fts.execute(params![tx.last_insert_rowid(), s.name, s.rel])?;
                }
            }
            tx.commit()?;
            p.added += chunk.len() as u64;
            p.elapsed_ms = started.elapsed().as_millis() as u64;
            on_progress(&p);
        }

        let now_missing: Vec<i64> = unseen
            .iter()
            .enumerate()
            .filter(|(i, (_, e))| !relinked_old.contains(i) && e.status != "missing")
            .map(|(_, (_, e))| e.id)
            .collect();
        {
            let tx = conn.transaction()?;
            {
                let mut stmt = tx.prepare_cached("UPDATE files SET status = 'missing' WHERE id = ?1")?;
                for id in &now_missing {
                    stmt.execute([id])?;
                }
            }
            tx.execute("UPDATE roots SET last_scanned_at = ?1 WHERE id = ?2", params![now_ms(), root_id])?;
            tx.commit()?;
        }
        p.missing = now_missing.len() as u64;
        p.phase = ScanPhase::Done;
        p.elapsed_ms = started.elapsed().as_millis() as u64;
        on_progress(&p);
        tracing::info!(root_id, ?p, "scan finished");
        Ok(p)
    }
}

/// Parallel directory walk. Hidden files, junk and symlinks are skipped;
/// macOS packages are reported as single files; other volumes aren't entered.
fn walk(root: &Path, tx: mpsc::SyncSender<Seen>, cancel: &AtomicBool, errors: &AtomicU64) {
    let walker = WalkBuilder::new(root)
        .hidden(true)
        .ignore(false)
        .git_ignore(false)
        .git_global(false)
        .git_exclude(false)
        .parents(false)
        .follow_links(false)
        .same_file_system(true)
        .build_parallel();

    walker.run(|| {
        let tx = tx.clone();
        Box::new(move |res| {
            if cancel.load(Ordering::Relaxed) {
                return WalkState::Quit;
            }
            let entry = match res {
                Ok(e) => e,
                Err(e) => {
                    tracing::debug!(error = %e, "walk error");
                    errors.fetch_add(1, Ordering::Relaxed);
                    return WalkState::Continue;
                }
            };
            if entry.depth() == 0 {
                return WalkState::Continue;
            }
            let name = entry.file_name().to_string_lossy();
            if JUNK.contains(&name.as_ref()) {
                return WalkState::Continue;
            }
            let Some(ft) = entry.file_type() else { return WalkState::Continue };
            let package = ft.is_dir() && is_package_ext(&ext_of(&name));
            if ft.is_dir() && !package {
                return WalkState::Continue;
            }
            if !ft.is_file() && !package {
                return WalkState::Continue; // symlinks, sockets, devices
            }
            let seen = entry
                .metadata()
                .map_err(|e| e.to_string())
                .and_then(|m| to_seen(root, entry.path(), &m));
            match seen {
                Ok(s) => {
                    if tx.send(s).is_err() {
                        return WalkState::Quit;
                    }
                }
                Err(e) => {
                    tracing::debug!(path = %entry.path().display(), error = %e, "skipped");
                    errors.fetch_add(1, Ordering::Relaxed);
                }
            }
            if package {
                WalkState::Skip
            } else {
                WalkState::Continue
            }
        })
    });
}

fn to_seen(root: &Path, path: &Path, m: &std::fs::Metadata) -> std::result::Result<Seen, String> {
    let rel = path.strip_prefix(root).map_err(|e| e.to_string())?;
    let rel = rel.to_str().ok_or("path is not valid UTF-8")?.to_owned();
    let name = path.file_name().and_then(|n| n.to_str()).ok_or("name is not valid UTF-8")?.to_owned();
    Ok(Seen {
        rel,
        name,
        size: if m.is_dir() { 0 } else { m.len() as i64 },
        mtime: to_ms(m.modified().ok()).unwrap_or(0),
        btime: to_ms(m.created().ok()),
        file_id: m.ino() as i64,
    })
}

fn to_ms(t: Option<SystemTime>) -> Option<i64> {
    t?.duration_since(UNIX_EPOCH).ok().map(|d| d.as_millis() as i64)
}

fn write_updates(conn: &mut Connection, updates: &[(i64, Seen)]) -> Result<u64> {
    if updates.is_empty() {
        return Ok(0);
    }
    let tx = conn.transaction()?;
    for (id, s) in updates {
        update_row(&tx, *id, s, false)?;
    }
    tx.commit()?;
    Ok(updates.len() as u64)
}

/// Refresh a row from disk. With `moved`, also rewrite its path, name and FTS entry.
fn update_row(tx: &Transaction, id: i64, s: &Seen, moved: bool) -> Result<()> {
    if moved {
        let ext = ext_of(&s.name);
        tx.prepare_cached(
            "UPDATE files SET rel_path = ?2, name = ?3, ext = ?4, kind = ?5, size = ?6, mtime = ?7, btime = ?8,
                    fs_file_id = ?9, status = 'ok', indexed_at = ?10 WHERE id = ?1",
        )?
        .execute(params![id, s.rel, s.name, ext, kind_for_ext(&ext), s.size, s.mtime, s.btime, s.file_id, now_ms()])?;
        tx.prepare_cached("DELETE FROM fts_names WHERE rowid = ?1")?.execute([id])?;
        tx.prepare_cached("INSERT INTO fts_names(rowid, name, rel_path) VALUES (?1, ?2, ?3)")?
            .execute(params![id, s.name, s.rel])?;
    } else {
        tx.prepare_cached(
            "UPDATE files SET size = ?2, mtime = ?3, btime = ?4, fs_file_id = ?5, status = 'ok', indexed_at = ?6
             WHERE id = ?1",
        )?
        .execute(params![id, s.size, s.mtime, s.btime, s.file_id, now_ms()])?;
    }
    Ok(())
}

/// Pair unseen DB entries with newly found paths. Returns (unseen index, new index).
/// Each pass accepts a key only when exactly one candidate exists on each side.
fn plan_relinks(unseen: &[(String, Existing)], new_files: &[Seen]) -> Vec<(usize, usize)> {
    let mut m = Matcher { unseen, new_files, used_old: HashSet::new(), used_new: HashSet::new(), out: Vec::new() };
    if unseen.is_empty() || new_files.is_empty() {
        return m.out;
    }
    // 1. Same file id: rename/move on the same volume. Guard against inode reuse
    //    after delete+create by also requiring the same name or size.
    m.pass(
        |e| e.file_id.filter(|&id| id != 0),
        |s| (s.file_id != 0).then_some(s.file_id),
        |e, s| e.name == s.name || e.size == Some(s.size),
    );
    // 2. Moved between folders, content untouched.
    m.pass(|e| Some((e.name.clone(), e.size?, e.mtime?)), |s| Some((s.name.clone(), s.size, s.mtime)), |_, _| true);
    // 3. Renamed (and maybe moved), untouched, big enough to be distinctive.
    m.pass(
        |e| e.size.filter(|&n| n >= MIN_SIZE_FOR_STAT_MATCH).zip(e.mtime),
        |s| (s.size >= MIN_SIZE_FOR_STAT_MATCH).then_some((s.size, s.mtime)),
        |_, _| true,
    );
    m.out
}

struct Matcher<'a> {
    unseen: &'a [(String, Existing)],
    new_files: &'a [Seen],
    used_old: HashSet<usize>,
    used_new: HashSet<usize>,
    out: Vec<(usize, usize)>,
}

impl Matcher<'_> {
    fn pass<K: Hash + Eq>(
        &mut self,
        key_old: impl Fn(&Existing) -> Option<K>,
        key_new: impl Fn(&Seen) -> Option<K>,
        accept: impl Fn(&Existing, &Seen) -> bool,
    ) {
        let olds = unique_by(
            self.unseen.iter().enumerate().filter(|(i, _)| !self.used_old.contains(i)).filter_map(|(i, (_, e))| key_old(e).map(|k| (k, i))),
        );
        let news = unique_by(
            self.new_files.iter().enumerate().filter(|(i, _)| !self.used_new.contains(i)).filter_map(|(i, s)| key_new(s).map(|k| (k, i))),
        );
        for (k, oi) in olds {
            if let Some(&ni) = news.get(&k) {
                if accept(&self.unseen[oi].1, &self.new_files[ni]) {
                    self.used_old.insert(oi);
                    self.used_new.insert(ni);
                    self.out.push((oi, ni));
                }
            }
        }
    }
}

/// Map key → index, dropping every key that occurs more than once (ambiguous).
fn unique_by<K: Hash + Eq>(pairs: impl Iterator<Item = (K, usize)>) -> HashMap<K, usize> {
    let mut map: HashMap<K, Option<usize>> = HashMap::new();
    for (k, i) in pairs {
        map.entry(k).and_modify(|v| *v = None).or_insert(Some(i));
    }
    map.into_iter().filter_map(|(k, v)| v.map(|i| (k, i))).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{FileQuery, SortKey, Source};
    use std::fs;
    use std::path::PathBuf;

    fn setup() -> (tempfile::TempDir, Library, i64, PathBuf) {
        let tmp = tempfile::tempdir().unwrap();
        let lib_path = tmp.path().join("library.db");
        let lib = Library::open(&lib_path).unwrap();
        let content = tmp.path().join("content");
        fs::create_dir_all(content.join("sub")).unwrap();
        let root = lib.add_roots(std::slice::from_ref(&content)).unwrap().remove(0);
        (tmp, lib, root.id, content.canonicalize().unwrap())
    }

    fn scan(lib: &Library, root: i64) -> ScanProgress {
        lib.scan_root(root, &AtomicBool::new(false), &mut |_| {}).unwrap()
    }

    fn all(lib: &Library, text: &str) -> Vec<crate::model::FileRow> {
        lib.list_files(&FileQuery {
            source: Source::All,
            text: text.into(),
            sort: SortKey::Name,
            ascending: true,
            offset: 0,
            limit: 100,
        })
        .unwrap()
        .items
    }

    #[test]
    fn first_scan_then_incremental() {
        let (_t, lib, root, dir) = setup();
        fs::write(dir.join("a.jpg"), b"aaaa").unwrap();
        fs::write(dir.join("sub/b.pdf"), b"bbbbbb").unwrap();
        fs::write(dir.join(".hidden"), b"x").unwrap();
        fs::write(dir.join(".DS_Store"), b"x").unwrap();
        fs::create_dir_all(dir.join("Deck.key/Data")).unwrap();
        fs::write(dir.join("Deck.key/Data/inner.bin"), b"zz").unwrap();

        let p = scan(&lib, root);
        assert_eq!((p.phase, p.added, p.missing), (ScanPhase::Done, 3, 0));
        let names: Vec<_> = all(&lib, "").into_iter().map(|f| (f.name, f.kind)).collect();
        assert_eq!(
            names,
            vec![("a.jpg".into(), "image".into()), ("b.pdf".into(), "pdf".into()), ("Deck.key".into(), "presentation".into())]
        );

        // Nothing changed → nothing written.
        let p = scan(&lib, root);
        assert_eq!((p.added, p.updated, p.missing, p.relinked), (0, 0, 0, 0));

        // Edit → updated.
        fs::write(dir.join("a.jpg"), b"aaaa-edited").unwrap();
        let p = scan(&lib, root);
        assert_eq!(p.updated, 1);
        assert_eq!(all(&lib, "a.jpg")[0].size, 11);
    }

    #[test]
    fn rename_and_move_keep_identity() {
        let (_t, lib, root, dir) = setup();
        fs::write(dir.join("photo.jpg"), vec![7u8; 10_000]).unwrap();
        fs::write(dir.join("notes.txt"), b"hello").unwrap();
        scan(&lib, root);
        let before = all(&lib, "");
        let photo_id = before.iter().find(|f| f.name == "photo.jpg").unwrap().id;
        let notes_id = before.iter().find(|f| f.name == "notes.txt").unwrap().id;

        fs::rename(dir.join("photo.jpg"), dir.join("sub/holiday.jpg")).unwrap();
        fs::rename(dir.join("notes.txt"), dir.join("sub/notes.txt")).unwrap();
        let p = scan(&lib, root);
        assert_eq!((p.relinked, p.added, p.missing), (2, 0, 0));

        let after = all(&lib, "");
        let holiday = after.iter().find(|f| f.name == "holiday.jpg").unwrap();
        assert_eq!(holiday.id, photo_id, "tags and metadata follow the file");
        assert!(holiday.path.ends_with("sub/holiday.jpg"));
        assert_eq!(after.iter().find(|f| f.name == "notes.txt").unwrap().id, notes_id);
        // FTS follows the rename.
        assert_eq!(all(&lib, "holiday").len(), 1);
        assert!(all(&lib, "photo").is_empty());
    }

    #[test]
    fn deleted_files_become_missing_then_recover() {
        let (_t, lib, root, dir) = setup();
        fs::write(dir.join("gone.txt"), b"bye").unwrap();
        scan(&lib, root);
        let backup = fs::read(dir.join("gone.txt")).unwrap();
        fs::remove_file(dir.join("gone.txt")).unwrap();
        let p = scan(&lib, root);
        assert_eq!(p.missing, 1);
        assert_eq!(all(&lib, "")[0].status, "missing");
        assert_eq!(lib.stats().unwrap().missing, 1);

        fs::write(dir.join("gone.txt"), backup).unwrap();
        let p = scan(&lib, root);
        assert_eq!((p.missing, p.updated), (0, 1));
        assert_eq!(all(&lib, "")[0].status, "ok");
    }

    #[test]
    fn cancelled_scan_marks_nothing_missing() {
        let (_t, lib, root, dir) = setup();
        fs::write(dir.join("keep.txt"), b"k").unwrap();
        scan(&lib, root);
        let p = lib.scan_root(root, &AtomicBool::new(true), &mut |_| {}).unwrap();
        assert_eq!(p.phase, ScanPhase::Cancelled);
        assert_eq!(all(&lib, "")[0].status, "ok");
    }

    #[test]
    fn overlapping_roots_rejected_and_removal_keeps_disk() {
        let (_t, lib, root, dir) = setup();
        assert!(lib.add_roots(std::slice::from_ref(&dir)).is_err(), "duplicate");
        assert!(lib.add_roots(&[dir.join("sub")]).is_err(), "nested");
        assert!(lib.add_roots(&[dir.parent().unwrap().to_path_buf()]).is_err(), "parent");

        fs::write(dir.join("x.txt"), b"x").unwrap();
        scan(&lib, root);
        lib.remove_root(root).unwrap();
        assert!(all(&lib, "").is_empty());
        assert!(dir.join("x.txt").exists(), "files on disk untouched");
    }

    #[test]
    fn paging_and_sorting() {
        let (_t, lib, root, dir) = setup();
        for i in 0..25 {
            fs::write(dir.join(format!("f{i:02}.txt")), vec![0u8; i]).unwrap();
        }
        scan(&lib, root);
        let page = lib
            .list_files(&FileQuery {
                source: Source::Root { id: root },
                text: "".into(),
                sort: SortKey::Size,
                ascending: false,
                offset: 10,
                limit: 10,
            })
            .unwrap();
        assert_eq!(page.total, 25);
        assert_eq!(page.items.len(), 10);
        assert_eq!(page.items[0].name, "f14.txt");
        assert_eq!(lib.stats().unwrap().by_kind.get("document"), Some(&25));
    }
}
