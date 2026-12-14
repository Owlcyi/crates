//! `flib bench-scan <folder> [db-dir]`: index a folder into a throwaway (or given)
//! library and time the first and an incremental rescan, plus a few queries.

use std::path::PathBuf;
use std::sync::atomic::AtomicBool;
use std::time::Instant;

use flib_core::model::{FileQuery, SortKey, Source};
use flib_core::thumbs::{Lookup, SizeClass, Thumbs};
use flib_core::{db, Library};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    let (Some(cmd), Some(folder)) = (args.get(1), args.get(2)) else {
        eprintln!("usage: flib bench-scan <folder> [db-dir]\n       flib bench-thumbs <folder> [db-dir]");
        std::process::exit(2);
    };
    if cmd != "bench-scan" && cmd != "bench-thumbs" {
        return Err(format!("unknown command {cmd}").into());
    }
    let db_dir = args.get(3).map(PathBuf::from).unwrap_or_else(|| std::env::temp_dir().join("flib-bench"));
    std::fs::create_dir_all(&db_dir)?;
    let db_path = db_dir.join("library.db");
    for suffix in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(format!("{}{suffix}", db_path.display()));
    }
    let mut conn = db::open(&db_path)?;
    db::migrate(&mut conn, db::LIBRARY_MIGRATIONS)?;
    drop(conn);

    let lib = Library::open(&db_path)?;
    let root = lib.add_roots(&[PathBuf::from(folder)])?.remove(0);
    let cancel = AtomicBool::new(false);

    if cmd == "bench-thumbs" {
        lib.scan_root(root.id, &cancel, &mut |_| {})?;
        return bench_thumbs(&lib);
    }

    for label in ["first scan", "rescan (no changes)"] {
        let t = Instant::now();
        let p = lib.scan_root(root.id, &cancel, &mut |_| {})?;
        println!(
            "{label:<22} {:>8.0} ms  scanned={} added={} updated={} missing={} errors={}",
            t.elapsed().as_secs_f64() * 1e3, p.scanned, p.added, p.updated, p.missing, p.errors
        );
    }

    for (label, text, sort) in [
        ("query: all by name", "", SortKey::Name),
        ("query: all by mtime", "", SortKey::Mtime),
        ("query: text 'report'", "report", SortKey::Name),
        ("query: text 'a' (LIKE)", "a", SortKey::Size),
    ] {
        let q = FileQuery { source: Source::All, text: text.into(), sort, ascending: true, offset: 5_000, limit: 300 };
        let t = Instant::now();
        let page = lib.list_files(&q)?;
        println!("{label:<22} {:>8.1} ms  total={} page={}", t.elapsed().as_secs_f64() * 1e3, page.total, page.items.len());
    }
    let t = Instant::now();
    let stats = lib.stats()?;
    println!("{:<22} {:>8.1} ms  total={}", "stats", t.elapsed().as_secs_f64() * 1e3, stats.total);
    Ok(())
}

/// Render a grid thumbnail for every file (4 threads), then read them all back from cache.
fn bench_thumbs(lib: &Library) -> Result<(), Box<dyn std::error::Error>> {
    let q = FileQuery { source: Source::All, text: String::new(), sort: SortKey::Name, ascending: true, offset: 0, limit: 2_000 };
    let files = lib.list_files(&q)?.items;
    let thumbs = Thumbs::new(lib.db_path())?;
    let ok = std::sync::atomic::AtomicUsize::new(0);
    let t = Instant::now();
    std::thread::scope(|s| {
        for chunk in files.chunks(files.len().div_ceil(4).max(1)) {
            let (thumbs, ok) = (&thumbs, &ok);
            s.spawn(move || {
                for f in chunk {
                    if let Ok(Some(_)) = thumbs.generate(f.id, SizeClass::Grid) {
                        ok.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    }
                }
            });
        }
    });
    let gen = t.elapsed();
    let t = Instant::now();
    let hits = files.iter().filter(|f| matches!(thumbs.lookup(f.id, SizeClass::Grid), Ok(Lookup::Hit(_)))).count();
    let read = t.elapsed();
    println!(
        "rendered {}/{} in {:.0} ms ({:.1} ms each, 4 threads); cache read {} in {:.0} ms ({:.2} ms each)",
        ok.into_inner(), files.len(), gen.as_secs_f64() * 1e3, gen.as_secs_f64() * 1e3 / files.len().max(1) as f64,
        hits, read.as_secs_f64() * 1e3, read.as_secs_f64() * 1e3 / hits.max(1) as f64
    );
    Ok(())
}
