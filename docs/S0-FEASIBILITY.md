# S0: Native feasibility results

Status: **complete, all gates passed** · Date: 2026-12-14
Spike code and raw logs: local git tag `s0-spikes` (branch `archive/s0-spikes`, not merged, not published)

## Environment

| | |
|---|---|
| Machine | Apple M5, 16 GB, macOS 27.2.1, built-in **60 Hz** Liquid Retina display |
| Swift | 6.4.2 (Command Line Tools), GRDB 7.12.1, system SQLite 3.54.0 |
| Reference | Tauri app at `5a82cf6` (M2) and the Rust `flib` CLI (rusqlite, bundled SQLite 3.46.0) |
| Data | Copies only. Tests used a generated 100,100-file tree, a real documents folder, read only (25.7k–29.3k files), a 396-file media set and a copy of the real library (25,622 files) |

All numbers are measured medians unless a range is given. Ranges are min–max across runs.

## Gates

| # | Gate | Result | |
|---|---|---|---|
| 1 | 100k-item grid scrolls at 60 fps | NSCollectionView and LazyVGrid: 0 dropped frames at 100k and 1M items | ✅ |
| 2 | Quick Look thumbnails at least as fast as Rust | Swift 1.6× faster from cold | ✅ |
| 3 | Tauri `library.db` opens with GRDB, FTS5 works | 18/18 checks; the Rust core reads the GRDB-written file back | ✅ |
| 4 | First scan within 1.5× of Rust | 1.24× (100k), 1.11× (29k real); identical rows | ✅ |
| 5 | Memory and scrolling measured | Swift grid 40–45 MB at first frame; Tauri start screen alone 82 MB | ✅ (partial, see Limitations) |

## 1. Grid: 100k items

A display link scrolls both grids through the same script: steady scroll at 2,000 pt/s for 8 s, a 20,000 pt/s fling for 5 s,
then jumps to 25/50/75/100/0 %. Cells are 160×190 pt, 7 columns. "Work" is the synchronous main-thread layout
time per frame. A frame counts as dropped if it takes more than 1.5× the 16.7 ms budget.

| 100k items | First frame | Memory first / peak | Dropped | Work p50 / p95 (steady) | Jump layout |
|---|---|---|---|---|---|
| NSCollectionView, synthetic images | 162–178 ms | 40–42 / 61 MB | 0 | 0.9 / 2.1 ms | 2.9–3.5 ms |
| LazyVGrid, synthetic images | 152–158 ms | 47 / 83 MB | 0 | 2.0–2.2 / 7.8–9.1 ms | 6.1–10.3 ms |
| NSCollectionView, cached thumbnails | 285–347 ms | 45 / 209 MB | 0 | 0.3 / 1.2–1.3 ms | 2.0–3.0 ms |
| LazyVGrid, cached thumbnails | 230–242 ms | 26 / 213 MB | 0 | 0.9–1.1 / 6.3–7.2 ms | 5.3–7.0 ms |

At **1M items**: NSCollectionView 47/68 MB with p95 work 2.1 ms; LazyVGrid 54/89 MB with p95 work 8.9 ms. Neither dropped a frame.

- Both are smooth at 60 Hz. The earlier assessment overstated the risk of LazyVGrid.
- NSCollectionView does **3–5× less main-thread work** per frame. LazyVGrid's p95 (6–9 ms) already exceeds the 8.3 ms budget at 120 Hz.
- Memory follows the thumbnail cache (256 MB budget), not the item count.

**Decision:** the grid uses NSCollectionView with a custom O(1) layout. SwiftUI is used for the surrounding UI.

## 2. Quick Look thumbnails

396 real files (146 photos including HEIC and TIFF, 150 PDFs, 60 H.264 videos, 40 fonts). Each tool ran on its own fresh APFS clone,
so no system cache was warm. Same files, same order, 4 in flight.

| | Rust (objc2) | Swift (`QLThumbnailGenerator`) |
|---|---|---|
| Cold, run A / B | 7,088 / 7,279 ms | 4,459 / 4,544 ms |
| Real previews | 396/396 | 396/396 |
| Study set, 2,000 files (mostly icons) | 3,094 ms | 1,986 ms |

- Per-file latency p50/p95 (Swift, cold): image 26.8/98.4 ms, PDF 26.8/178.6 ms, video 17.3/23.1 ms, font 12.1/27.4 ms.
- Requests in flight (warm): 1 → 102 files/s, 2 → 235, 4 → 363, 8 → 407, 16 → 410. **Use 4–6** (latency doubles past 4).
- Progressive: the type icon arrives in 0.1–0.3 ms and the thumbnail in 9–11 ms, so cells are never blank.
- Disk hit with full decode: p50 0.51 ms, p95 5.0 ms. NSCache hit: under 1 µs. Average file size 90 KB.
- A 512 px thumbnail decodes to about 1 MB. **The grid size class will be 2× the cell size** (about 270 KB); 1280 px stays for the inspector.

## 3. Database compatibility (GRDB)

On a copy of the real library: opened as a `DatabasePool` in 10 ms; SQLite 3.54 is at least 3.43, as `contentless_delete`
requires; FTS5 is present; `user_version` 2 matches `schema.rs`; all 40 schema objects are identical; integrity and FTS checks pass;
trigram FTS results equal a full LIKE scan (0.04–0.10 ms per query); a 300-row page query takes 2.4 ms p50; the full ID list for the grid
takes 6.7 ms; contentless delete and re-insert work; a tag DAG write and closure-join query work; GRDB added no tables and left `user_version` unchanged.
**Reverse check:** the Rust `flib-core` opened the GRDB-written copy and returned the tagged file and the same FTS counts.

## 4. Scanning

Walk only, 100,100 files: `FileManager` enumerator 751 ms · `getattrlistbulk` ×1 110 ms · **×4 42 ms** · ×10 56 ms.

Full pipeline (walk → diff → batched insert into `files` and `fts_names`, same SQL as `scan.rs`), 5 runs:

| | Rust first | Swift first | Rust rescan | Swift rescan |
|---|---|---|---|---|
| 100k generated | 1,278 ms | 1,579 ms (1.24×) | 126 ms | 142 ms (1.13×) |
| 29k real | 613 ms | 679 ms (1.11×) | 88 ms | 80 ms (0.91×) |

- The Swift and Rust databases have identical rows: 0 differences across rel_path, name, ext, kind, size, mtime, btime and file ID.
- Swift's time breaks down as walk 50–65 ms, diff 2 ms, insert about 1,500 ms. Raw C binding saved only 4 %; turning off checkpoint fullfsync
  had no measurable effect. The gap is the system SQLite build at FTS trigram inserts. A bundled SQLite is an option if it ever matters.

## Findings that change the design

1. **Use `getattrlistbulk`/`stat` for file identity, not `FileManager` dates.** `URLResourceValues` mtimes were 1 ms off for
   18 of 100k files (floating-point rounding), which would break the size + mtime relink passes.
2. **Normalise paths to NFC at the filesystem boundary.** Swift `String` treats NFC and NFD as equal, but SQLite does not.
   `String` keys are fast (13 ms vs 21 ms for `[UInt8]` keys, 100k paths), so the issue is correctness, not speed.
3. **Migrations become `.sql` files in CratesCore**, with a parity test against `legacy/tauri/.../schema.rs`, instead of the spike's
   runtime parsing of the Rust source.
4. `kinds.rs` classifies `.mts` as video, but here those files are TypeScript declarations. Use UTType conformance when an extension is ambiguous.
5. A read-only SQLite open fails on a WAL database with no `-shm` file. Open read-write, or use `immutable=1` for inspection tools.

## Memory and size

| | Measured |
|---|---|
| Swift NSCollectionView, 100k, first frame | 40–45 MB |
| Swift, after scrolling with the thumbnail cache filled | 205–213 MB peak |
| Tauri, start screen only (no library open) | 82 MB = app 27 + WebContent 38 + GPU 12 + Networking 5 |
| Tauri `Library.app` bundle | 9.66 MiB |
| Swift spike binary with GRDB, stripped | 3.3 MB |

## Limitations

- **120 Hz not measured:** the display is 60 Hz. Re-run the grid spike on a ProMotion Mac.
- **Tauri with a library open, and Tauri scrolling, not measured.** Opening a library needs a click, and automating that requires
  Accessibility permission, which was not requested. The 82 MB above is a lower bound.
- Scrolling was programmatic. Not tested: trackpad momentum, marquee selection, keyboard navigation, drag and drop.
- Results come from one machine with a warm file cache (except the thumbnail cold runs). There was no cold-boot scan.
- The minimum macOS (15) SQLite version was inferred from SDK headers (macOS 26 SDK: 3.51), not run on that OS.

## Blocker for S1

**Install Xcode.** The Command Line Tools have no SwiftUI macro plugins (`@State` fails to compile), and app bundles, signing,
Previews and Instruments all need Xcode.
