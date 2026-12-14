//! Thumbnail cache (ARCHITECTURE.md §2.8).
//!
//! Layout: `<library>/thumbs/ab/cd/<key>.{jpg,png}`. The key hashes the file id,
//! its size and mtime, the size class and the generator version, so an edited
//! file gets a fresh thumbnail and old ones stay valid for offline drives.
//! The `thumbs` table tracks bytes and last use for LRU eviction under a budget.

mod pool;
#[cfg(target_os = "macos")]
mod quicklook;

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use rusqlite::{params, Connection, OptionalExtension};

use crate::{db, now_ms, Result};

pub use pool::Pool;

/// Bump when generation output changes, so cached/failed entries are redone.
pub const GENERATOR_VERSION: u32 = 1;
const DEFAULT_BUDGET_BYTES: u64 = 2 * 1024 * 1024 * 1024;
const EVICT_EVERY: u64 = 64;
const TOUCH_AFTER_MS: i64 = 86_400_000;

/// Pixel size (longest side) for each size class.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SizeClass {
    Grid = 0,
    Large = 1,
}

impl SizeClass {
    pub fn from_index(i: u8) -> Option<Self> {
        match i {
            0 => Some(Self::Grid),
            1 => Some(Self::Large),
            _ => None,
        }
    }
    pub fn pixels(self) -> u32 {
        match self {
            Self::Grid => 512,
            Self::Large => 1280,
        }
    }
}

/// An encoded thumbnail image.
#[derive(Debug, Clone)]
pub struct Encoded {
    pub bytes: Vec<u8>,
    pub ext: &'static str,
    pub mime: &'static str,
}

#[derive(Debug)]
pub enum Lookup {
    /// Ready to serve from disk.
    Hit(Encoded),
    /// Not cached; `generate` will try.
    Miss,
    /// Known to fail for this version, or the file isn't reachable and nothing is cached.
    Unavailable,
}

/// Thumbnails for one library.
pub struct Thumbs {
    db_path: PathBuf,
    dir: PathBuf,
    budget: u64,
    generated: AtomicU64,
}

struct FileInfo {
    abs: Option<PathBuf>,
    ext: String,
    kind: String,
    width: Option<i64>,
    key: String,
    cached_key: Option<String>,
    cached_state: Option<String>,
    cached_gen: Option<String>,
    last_used: Option<i64>,
}

impl Thumbs {
    pub fn new(db_path: impl Into<PathBuf>) -> Result<Self> {
        let db_path = db_path.into();
        let dir = db_path.parent().unwrap_or(Path::new(".")).join("thumbs");
        std::fs::create_dir_all(&dir)?;
        Ok(Self { db_path, dir, budget: DEFAULT_BUDGET_BYTES, generated: AtomicU64::new(0) })
    }

    pub fn with_budget(mut self, bytes: u64) -> Self {
        self.budget = bytes;
        self
    }

    fn conn(&self) -> Result<Connection> {
        db::open(&self.db_path)
    }

    fn path_for(&self, key: &str, ext: &str) -> PathBuf {
        self.dir.join(&key[0..2]).join(&key[2..4]).join(format!("{key}.{ext}"))
    }

    /// Fast path: serve from disk if a current thumbnail exists. Cheap; safe to call on any thread.
    pub fn lookup(&self, file_id: i64, class: SizeClass) -> Result<Lookup> {
        let conn = self.conn()?;
        let Some(info) = file_info(&conn, file_id, class)? else { return Ok(Lookup::Unavailable) };
        let generator = generator_tag();
        if info.cached_key.as_deref() == Some(&info.key) {
            match info.cached_state.as_deref() {
                Some("failed") if info.cached_gen.as_deref() == Some(&generator) => return Ok(Lookup::Unavailable),
                Some("ready") => {
                    for (ext, mime) in [("jpg", "image/jpeg"), ("png", "image/png")] {
                        if let Ok(bytes) = std::fs::read(self.path_for(&info.key, ext)) {
                            if info.last_used.is_none_or(|t| now_ms() - t > TOUCH_AFTER_MS) {
                                conn.execute(
                                    "UPDATE thumbs SET last_used = ?1 WHERE file_id = ?2 AND size_class = ?3",
                                    params![now_ms(), file_id, class as i64],
                                )?;
                            }
                            return Ok(Lookup::Hit(Encoded { bytes, ext, mime }));
                        }
                    }
                }
                _ => {}
            }
        }
        // Not cached: only worth generating if the file is reachable.
        Ok(match info.abs {
            Some(ref p) if p.exists() => Lookup::Miss,
            _ => Lookup::Unavailable,
        })
    }

    /// Slow path: render with QuickLook, store, and return the image.
    pub fn generate(&self, file_id: i64, class: SizeClass) -> Result<Option<Encoded>> {
        let conn = self.conn()?;
        let Some(info) = file_info(&conn, file_id, class)? else { return Ok(None) };
        let Some(abs) = info.abs.filter(|p| p.exists()) else { return Ok(None) };

        let result = render(&abs, class.pixels(), &info.ext);
        let generator = generator_tag();
        let encoded = match result {
            Ok(e) => e,
            Err(err) => {
                tracing::debug!(file_id, path = %abs.display(), %err, "thumbnail failed");
                conn.execute(
                    "INSERT INTO thumbs(file_id, size_class, cache_key, bytes, last_used, state, generator)
                     VALUES (?1, ?2, ?3, 0, ?4, 'failed', ?5)
                     ON CONFLICT(file_id, size_class) DO UPDATE SET cache_key = excluded.cache_key,
                       bytes = 0, state = 'failed', generator = excluded.generator, last_used = excluded.last_used",
                    params![file_id, class as i64, info.key, now_ms(), generator],
                )?;
                return Ok(None);
            }
        };

        let path = self.path_for(&info.key, encoded.ext);
        write_atomic(&path, &encoded.bytes)?;
        if let Some(old) = info.cached_key.filter(|k| *k != info.key) {
            self.remove_files(&old);
        }
        conn.execute(
            "INSERT INTO thumbs(file_id, size_class, cache_key, bytes, last_used, state, generator)
             VALUES (?1, ?2, ?3, ?4, ?5, 'ready', ?6)
             ON CONFLICT(file_id, size_class) DO UPDATE SET cache_key = excluded.cache_key,
               bytes = excluded.bytes, last_used = excluded.last_used, state = 'ready',
               generator = excluded.generator",
            params![file_id, class as i64, info.key, encoded.bytes.len() as i64, now_ms(), generator],
        )?;

        // Images: record pixel dimensions while we're here (header read only).
        if info.kind == "image" && info.width.is_none() {
            if let Ok(dim) = imagesize::size(&abs) {
                conn.execute(
                    "UPDATE files SET width = ?1, height = ?2 WHERE id = ?3",
                    params![dim.width as i64, dim.height as i64, file_id],
                )?;
            }
        }

        if self.generated.fetch_add(1, Ordering::Relaxed) % EVICT_EVERY == EVICT_EVERY - 1 {
            if let Err(e) = self.evict() {
                tracing::warn!(error = %e, "thumbnail eviction failed");
            }
        }
        Ok(Some(encoded))
    }

    /// Delete least-recently-used thumbnails until the cache is under 90% of its budget.
    pub fn evict(&self) -> Result<u64> {
        let conn = self.conn()?;
        let total: i64 = conn.query_row("SELECT COALESCE(SUM(bytes), 0) FROM thumbs WHERE state = 'ready'", [], |r| r.get(0))?;
        let mut total = total as u64;
        if total <= self.budget {
            return Ok(0);
        }
        let target = self.budget / 10 * 9;
        let mut stmt = conn.prepare(
            "SELECT file_id, size_class, cache_key, bytes FROM thumbs WHERE state = 'ready' ORDER BY last_used ASC",
        )?;
        let victims: Vec<(i64, i64, String, i64)> =
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?.collect::<rusqlite::Result<_>>()?;
        drop(stmt);
        let mut removed = 0;
        for (file_id, class, key, bytes) in victims {
            if total <= target {
                break;
            }
            self.remove_files(&key);
            conn.execute("DELETE FROM thumbs WHERE file_id = ?1 AND size_class = ?2", params![file_id, class])?;
            total = total.saturating_sub(bytes as u64);
            removed += 1;
        }
        tracing::info!(removed, "thumbnail cache evicted");
        Ok(removed)
    }

    /// Remove cached images for these keys (used when files leave the library).
    pub fn remove_keys(&self, keys: &[String]) {
        for k in keys {
            self.remove_files(k);
        }
    }

    fn remove_files(&self, key: &str) {
        for ext in ["jpg", "png"] {
            let _ = std::fs::remove_file(self.path_for(key, ext));
        }
    }
}

fn generator_tag() -> String {
    format!("ql{GENERATOR_VERSION}")
}

fn cache_key(file_id: i64, size: i64, mtime: i64, class: SizeClass) -> String {
    let mut h = blake3::Hasher::new();
    for n in [file_id, size, mtime, class as i64, GENERATOR_VERSION as i64] {
        h.update(&n.to_le_bytes());
    }
    h.finalize().to_hex()[..32].to_string()
}

fn file_info(conn: &Connection, file_id: i64, class: SizeClass) -> Result<Option<FileInfo>> {
    let row = conn
        .query_row(
            "SELECT f.rel_path, COALESCE(f.ext, ''), COALESCE(f.kind, 'other'), COALESCE(f.size, 0),
                    COALESCE(f.mtime, 0), f.width, f.status, r.rel_path, v.last_mount_path,
                    t.cache_key, t.state, t.generator, t.last_used
             FROM files f
             JOIN roots r ON r.id = f.root_id
             LEFT JOIN volumes v ON v.id = r.volume_id
             LEFT JOIN thumbs t ON t.file_id = f.id AND t.size_class = ?2
             WHERE f.id = ?1",
            params![file_id, class as i64],
            |r| {
                let rel: String = r.get(0)?;
                let status: String = r.get(6)?;
                let root_rel: String = r.get(7)?;
                let mount: Option<String> = r.get(8)?;
                let abs = (status != "offline")
                    .then(|| Path::new(mount.as_deref().unwrap_or("/")).join(root_rel).join(rel));
                let size: i64 = r.get(3)?;
                let mtime: i64 = r.get(4)?;
                Ok(FileInfo {
                    abs,
                    ext: r.get(1)?,
                    kind: r.get(2)?,
                    width: r.get(5)?,
                    key: cache_key(file_id, size, mtime, class),
                    cached_key: r.get(9)?,
                    cached_state: r.get(10)?,
                    cached_gen: r.get(11)?,
                    last_used: r.get(12)?,
                })
            },
        )
        .optional()?;
    Ok(row)
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension(format!("tmp{}", std::process::id()));
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

#[cfg(target_os = "macos")]
fn render(path: &Path, max_px: u32, ext: &str) -> std::result::Result<Encoded, String> {
    quicklook::generate(path, max_px, ext)
}

#[cfg(not(target_os = "macos"))]
fn render(_path: &Path, _max_px: u32, _ext: &str) -> std::result::Result<Encoded, String> {
    Err("thumbnails are only implemented on macOS".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Library;
    use std::sync::atomic::AtomicBool;

    // A valid 2×1 red/blue PNG.
    const PNG: &[u8] = &[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00,
        0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x7B, 0x40, 0xE8, 0xDD, 0x00, 0x00, 0x00,
        0x0F, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x42, 0x0C, 0xFF, 0x01, 0x00, 0x0F,
        0xF2, 0x02, 0xFE, 0x2B, 0x8E, 0x6B, 0x96, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60,
        0x82,
    ];

    fn setup(files: &[(&str, &[u8])]) -> (tempfile::TempDir, Library, Thumbs) {
        let tmp = tempfile::tempdir().unwrap();
        let lib = Library::open(tmp.path().join("library.db")).unwrap();
        let content = tmp.path().join("content");
        std::fs::create_dir_all(&content).unwrap();
        for (name, bytes) in files {
            std::fs::write(content.join(name), bytes).unwrap();
        }
        let root = lib.add_roots(&[content]).unwrap().remove(0);
        lib.scan_root(root.id, &AtomicBool::new(false), &mut |_| {}).unwrap();
        let thumbs = Thumbs::new(lib.db_path()).unwrap();
        (tmp, lib, thumbs)
    }

    fn id_of(lib: &Library, name: &str) -> i64 {
        let q = crate::model::FileQuery {
            source: crate::model::Source::All,
            text: String::new(),
            sort: crate::model::SortKey::Name,
            ascending: true,
            offset: 0,
            limit: 100,
        };
        lib.list_files(&q).unwrap().items.into_iter().find(|f| f.name == name).unwrap().id
    }

    #[test]
    fn keys_change_with_content() {
        assert_eq!(cache_key(1, 10, 20, SizeClass::Grid), cache_key(1, 10, 20, SizeClass::Grid));
        assert_ne!(cache_key(1, 10, 20, SizeClass::Grid), cache_key(1, 10, 21, SizeClass::Grid));
        assert_ne!(cache_key(1, 10, 20, SizeClass::Grid), cache_key(1, 10, 20, SizeClass::Large));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn generates_caches_and_reuses() {
        let (_t, lib, thumbs) = setup(&[("pic.png", PNG), ("notes.txt", b"Hello thumbnails\nline two")]);
        for name in ["pic.png", "notes.txt"] {
            let id = id_of(&lib, name);
            assert!(matches!(thumbs.lookup(id, SizeClass::Grid).unwrap(), Lookup::Miss), "{name} starts uncached");
            let img = thumbs.generate(id, SizeClass::Grid).unwrap().unwrap_or_else(|| panic!("{name} renders"));
            assert!(img.bytes.len() > 50);
            match thumbs.lookup(id, SizeClass::Grid).unwrap() {
                Lookup::Hit(hit) => assert_eq!(hit.bytes, img.bytes),
                other => panic!("{name}: expected cache hit, got {other:?}"),
            }
        }
        // Dimensions were recorded for the image.
        let pic = lib.list_files(&crate::model::FileQuery {
            source: crate::model::Source::Kind { kind: "image".into() },
            text: String::new(),
            sort: crate::model::SortKey::Name,
            ascending: true,
            offset: 0,
            limit: 10,
        }).unwrap().items.remove(0);
        assert_eq!((pic.width, pic.height), (Some(2), Some(1)));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn eviction_respects_budget() {
        let (_t, lib, thumbs) = setup(&[("a.txt", b"aaa"), ("b.txt", b"bbb"), ("c.txt", b"ccc")]);
        let thumbs = thumbs.with_budget(1);
        for n in ["a.txt", "b.txt", "c.txt"] {
            thumbs.generate(id_of(&lib, n), SizeClass::Grid).unwrap();
        }
        assert!(thumbs.evict().unwrap() >= 3);
        assert!(matches!(thumbs.lookup(id_of(&lib, "a.txt"), SizeClass::Grid).unwrap(), Lookup::Miss));
    }
}
