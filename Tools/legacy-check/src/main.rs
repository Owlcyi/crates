//! `legacy-check fixture <data-dir> <content-dir>`
//!     Builds a Tauri-format data directory with the legacy core: two libraries, one of them
//!     scanned from <content-dir> and tagged, then anonymises volume and path details.
//!
//! `legacy-check verify <data-dir>`
//!     Opens a data directory (normally one written by the Swift app) with the legacy core,
//!     the way the Tauri app does, and prints what it finds. Exits non-zero on any error.
//!
//! `legacy-check volume <path>`
//!     Prints how the legacy core anchors <path>: volume UUID, mount path, label, removable, relative path.
//!
//! `legacy-check scan <library.db> <content-dir>`
//!     Creates (or opens) a bare library database, adds <content-dir> as a root and scans it with
//!     the legacy scanner. Prints the scan's counters.
//!
//! `legacy-check rescan <library.db>`
//!     Scans every root of an existing library database (for instance one the Swift scanner
//!     wrote) with the legacy scanner and prints the counters of each scan.
//!
//! Always point `fixture`, `verify`, `scan` and `rescan` at a copy: they all write.

use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;

use flib_core::model::{FileQuery, SortKey, Source};
use flib_core::volumes::VolumeInfo;
use flib_core::{db, AppStore, Library};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let result = match (args.get(1).map(String::as_str), args.get(2), args.get(3)) {
        (Some("fixture"), Some(data), Some(content)) => fixture(Path::new(data), Path::new(content)),
        (Some("verify"), Some(data), None) => verify(Path::new(data)),
        (Some("volume"), Some(path), None) => volume(Path::new(path)),
        (Some("scan"), Some(db), Some(content)) => scan(Path::new(db), Path::new(content)),
        (Some("rescan"), Some(db), None) => rescan(Path::new(db)),
        _ => {
            eprintln!("usage: legacy-check fixture <data-dir> <content-dir>\n       legacy-check verify <data-dir>\n       legacy-check volume <path>\n       legacy-check scan <library.db> <content-dir>\n       legacy-check rescan <library.db>");
            std::process::exit(2);
        }
    };
    if let Err(e) = result {
        eprintln!("error: {e}");
        std::process::exit(1);
    }
}

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn fixture(data: &Path, content: &Path) -> Result<()> {
    let store = AppStore::open(data)?;
    let photos = store.create_library("Fixture Photos")?;
    store.create_library("Empty Archive")?;

    let db_path = store.library_db_path(&photos.id)?;
    {
        let lib = Library::open(&db_path)?;
        let root = lib.add_roots(&[PathBuf::from(content)])?.remove(0);
        let progress = lib.scan_root(root.id, &AtomicBool::new(false), &mut |_| {})?;
        println!("scanned {} files ({} errors)", progress.added, progress.errors);
    }
    {
        // Tags have no legacy API yet (planned for M2); this is the SQL its schema expects.
        let conn = db::open(&db_path)?;
        conn.execute_batch(
            "INSERT INTO tags (id, name, color, created_at) VALUES (1, 'Holiday', 'blue', 0), (2, 'Beach', NULL, 0);
             INSERT INTO tag_edges (parent_id, child_id) VALUES (1, 2);
             INSERT INTO tag_closure (ancestor_id, descendant_id, depth) VALUES (1, 1, 0), (2, 2, 0), (1, 2, 1);
             INSERT INTO file_tags (file_id, tag_id, added_at)
                 SELECT id, 2, 0 FROM files WHERE kind = 'image' ORDER BY id LIMIT 3;
             -- Anonymise everything that describes this machine.
             UPDATE volumes SET uuid = '00000000-0000-4000-8000-000000000000', label = 'Fixture Volume',
                 last_mount_path = '/Volumes/Fixture', is_removable = 0;
             UPDATE roots SET rel_path = 'Content', display_name = 'Content';
             UPDATE files SET fs_file_id = id;
             -- UPDATE leaves the old bytes in free pages; VACUUM rewrites the file without them.
             VACUUM;",
        )?;
    }
    store.open_library(&photos.id)?; // sets last_opened_at; "Empty Archive" keeps NULL
    for summary in store.list_libraries()? {
        println!("{} {:?} files={} tags={}", summary.id, summary.name, summary.file_count, summary.tag_count);
    }
    Ok(())
}

fn verify(data: &Path) -> Result<()> {
    let store = AppStore::open(data)?;
    let libraries = store.list_libraries()?;
    println!("libraries: {}", libraries.len());
    for summary in libraries {
        println!(
            "library {} name={:?} created_at={} last_opened_at={:?} files={} tags={}",
            summary.id, summary.name, summary.created_at, summary.last_opened_at, summary.file_count, summary.tag_count
        );
        let opened = store.open_library(&summary.id)?;
        let lib = Library::open(store.library_db_path(&summary.id)?)?;
        let stats = lib.stats()?;
        let query = FileQuery { source: Source::All, text: String::new(), sort: SortKey::Name, ascending: true, offset: 0, limit: 5 };
        let names: Vec<String> = lib.list_files(&query)?.items.into_iter().map(|f| f.name).collect();
        let conn = db::open(&store.library_db_path(&summary.id)?)?;
        let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        let meta_id: String = conn.query_row("SELECT value FROM meta WHERE key = 'library_id'", [], |r| r.get(0))?;
        println!(
            "  opened: user_version={version} meta.library_id_matches={} files={} tags={} roots={} first_files={names:?}",
            meta_id == summary.id, stats.total, opened.tag_count, stats.roots.len()
        );
    }
    Ok(())
}

fn volume(path: &Path) -> Result<()> {
    let (vol, rel) = VolumeInfo::split(&path.canonicalize()?)?;
    println!("uuid={} mount={} label={:?} removable={} rel={}", vol.uuid, vol.mount_path.display(), vol.label, vol.is_removable, rel.display());
    Ok(())
}

fn scan(db_path: &Path, content: &Path) -> Result<()> {
    let lib = Library::open(db_path)?;
    let root = lib.add_roots(&[PathBuf::from(content)])?.remove(0);
    let progress = lib.scan_root(root.id, &AtomicBool::new(false), &mut |_| {})?;
    println!("root={} {}", root.id, counters(&progress));
    Ok(())
}

fn rescan(db_path: &Path) -> Result<()> {
    let lib = Library::open(db_path)?;
    for root in lib.roots()? {
        let progress = lib.scan_root(root.id, &AtomicBool::new(false), &mut |_| {})?;
        println!("root={} {}", root.id, counters(&progress));
    }
    Ok(())
}

fn counters(p: &flib_core::model::ScanProgress) -> String {
    format!(
        "phase={:?} scanned={} added={} updated={} relinked={} missing={} errors={} elapsed_ms={}",
        p.phase, p.scanned, p.added, p.updated, p.relinked, p.missing, p.errors, p.elapsed_ms
    )
}
