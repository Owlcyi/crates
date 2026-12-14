# Crates: Architecture

Status: v0.3 (2026-12-14) · **Migrating from Tauri to a native Swift app** · S0 complete, S1 next
Stack: Swift 6 · SwiftUI + AppKit · GRDB on SQLite (FTS5) · QuickLookThumbnailing · Swift Concurrency · FSEvents

This is the single architecture reference for Crates. Related documents:
- [S0-FEASIBILITY.md](S0-FEASIBILITY.md): measured results of the native feasibility spikes
- [../legacy/tauri/HOW-IT-WORKS.md](../legacy/tauri/HOW-IT-WORKS.md): user and developer guide for the legacy Tauri app (M0–M2)

Crates was first built as a Tauri 2 + React + Rust app (milestones M0–M2, kept in `legacy/tauri/` as the reference).
On 2026-12-14 we decided to rebuild it as a native macOS app. Part 1 (research) and the database schema carry over unchanged.

---

## Part 1: What TagStudio does (research notes)

Source studied: `TagStudioDev/TagStudio` @ `9b155ca` (Dec 2026). Python + PySide6 (Qt) + SQLAlchemy on SQLite.

**Licensing note:** the repo is GPL-3.0 overall, but files carry per-file SPDX headers and some core modules
(sync, scanners, ignore, tag cache, file renderer) are marked MIT. We still copy **no code from either**.
Everything below is a description of behaviour, and our design is written from scratch (first in Rust/TS, now in Swift).

### 1.1 Library model and storage
- A library is **one folder**. TagStudio creates `<folder>/.TagStudio/` holding `ts_library.sqlite`,
  the thumbnail cache, and an ignore file (`.ts_ignore`, gitignore syntax).
- Metadata lives only in the SQLite DB. **No sidecar files and no writes to user files.**
- Limitations they list themselves on their roadmap: it can't index read-only folders, can't span multiple
  roots or drives, and a folder can't belong to two libraries. All three come from putting the DB *inside* the content folder.

### 1.2 Data model (tables)
| Table | Purpose |
|---|---|
| `entries` | One row per file: `path` (relative to library root, unique, NFD-normalised), `filename`, `suffix` (last ext, lowercase), `date_created`, `date_modified`, `file_size`, `date_added` |
| `tags` | `name`, `shorthand`, colour (FK into `tag_colors`), `is_category`, `is_hidden`, `icon`, `disambiguation_id` |
| `tag_aliases` | Alternate names per tag |
| `tag_parents` | `(parent_id, child_id)`: a **DAG with multiple parents** (not a tree) |
| `tag_entries` | Many-to-many file↔tag |
| `tag_colors` / `namespaces` | Colour palettes grouped by namespace (primary, optional secondary, border flag) |
| `category_exclusions` | Lets a tag opt out of showing under a given category |
| `text_fields`, `datetime_fields` | Per-entry custom fields; created by **copying a field template** (name + type) |

Tag semantics worth adopting:
- **Inheritance by substitution:** tagging a file `Shrek` implies all of its ancestors. A search for
  `Dreamworks` matches it. This is resolved at **query time** (expand the searched tag to itself plus its descendants),
  not by writing implied tags onto files.
- Names are **not unique**. Display names are disambiguated with a chosen parent, e.g. `Freddy (FNAF)`.
- "Category" tags group a file's tags in the inspector. "Hidden" tags (e.g. Archived) drop files from default results.
- An **in-memory tag cache** (all tags, normalised names/aliases, child map) backs fast tag autocomplete
  and descendant expansion. It is refreshed incrementally on edits.

### 1.3 Indexing and sync
- Walk: `ripgrep --files --null` subprocess if installed, otherwise a Python `os.scandir` walker. Gitignore-style rules plus a
  global ignore list (`.DS_Store`, `.Trashes`, `.Spotlight-V100`, `._*`, …). Symlinks are followed, with cycle detection.
- Reconcile against an in-memory **path→entry_id cache**:
  - a known path gets its stats refreshed (batched, 5k at a time)
  - a new path is stat'ed and inserted in 1k batches, sorted by mtime
  - a DB entry not seen on disk is marked **unlinked** (missing file, or whole parent folder missing)
- **No live file watching.** Sync is a full scan that the user triggers or that runs on open.

### 1.4 Tracking files without moving them: relinking
Identity is the **relative path**. When a file disappears, auto-relink tries three passes, each accepting
**only unique 1:1 matches** (ambiguous candidates are left for the user):
1. same filename + same (mtime, size): moved
2. same (mtime, size), any name: renamed/moved
3. same filename only: moved and edited

If the new path already has an entry, the two are merged. Anything left over goes to a "Fix Unlinked Entries" tool,
which can search again or remove entries. It never touches files on disk.

### 1.5 Search
- Hand-written tokenizer and recursive-descent parser that produce an AST (`ORList`, `ANDList`, `Not`, `Constraint[properties]`).
  Implicit AND, `OR`, `NOT`, parentheses, quoting.
- Constraint types: `tag:` (default), `tag_id:`, `path:` (smart-case substring or GLOB), `filetype:`
  (extension equivalence, e.g. jpg=jpeg=jfif, and compound `.tar.gz`), `mediatype:` (named extension groups that nest),
  `field:value[name=X]`, `special:untagged`.
- A visitor compiles the AST to one SQL boolean expression. Tag AND uses relational division
  (`GROUP BY entry HAVING COUNT(DISTINCT tag)=n`). Tags expand to descendants first.
- Paging with `LIMIT/OFFSET` + `COUNT(*) OVER()`. Sorting by added/created/modified/name/size/path/random.
  Long queries can be cancelled through SQLite's progress handler.
- **No full-text search of file contents** and no FTS index. Path search is `LIKE`/`instr`/`GLOB` (a table scan).

### 1.6 Thumbnails and previews
- A plugin-like set of Python **renderer classes**, one per media group (raster, RAW, vector, video, audio waveform,
  PDF, text/code, fonts, archives, Blender, Krita, CSP, ODF, PowerPoint, STL, …), picked by priority.
  It can look inside compressed files.
- Cache: `.TagStudio/thumbs/<folder>/<hash>.webp`. Key = hash of (path, mtime, theme, variant), so an edited
  file gets a new thumbnail automatically. Folders are capped at about 10 MiB and evicted **LRU at folder granularity**
  up to a user-set total size. Failed renders are remembered so they aren't retried.

### 1.7 Lessons
| Keep | Improve |
|---|---|
| Zero writes to user files; DB-only metadata | Library data **outside** content folders, so read-only folders, multiple roots and external drives work |
| DAG tags + query-time inheritance, aliases, colours | Precomputed **tag closure table** instead of runtime expansion |
| One AST for all search | Same AST also powers **smart collections** (stored as JSON) |
| Unique-match-only auto-relink | Add **APFS file IDs + partial content hashes** for much stronger identity |
| mtime-in-key thumbnail cache | Use **macOS QuickLook** for near-universal thumbnails instead of 20 hand-written renderers |
| | **FTS5** for filenames, fields and extracted text; **FSEvents** live watching; volume awareness |

---

---

## Part 2: Architecture

### 2.1 Guiding principles
1. **Originals are sacred.** The core opens user files read-only. Only the `FileOps` module can mutate the filesystem.
   Every mutation is an explicit, user-confirmed operation (rename, move, trash), logged and undoable.
   Deletion always goes to the Trash.
2. **Local-first, single file of truth.** One SQLite DB per library, WAL mode. No network.
3. **CratesCore owns the data; the app owns pixels.** Indexing, querying, thumbnailing and file operations live in the
   `CratesCore` package, which has no UI dependencies and is tested on its own. Views ask for ID lists and small models.
4. **One query engine.** Search bar, filter UI and smart collections all compile to the same `Query` AST, which compiles to SQL.
5. **One schema, two apps (until S4).** The Swift app and the legacy Tauri app read and write the same `library.db` format.

### 2.2 Project layout
```
Crates/
├─ Crates.xcodeproj               Xcode project (app target + test targets)
├─ App/                           App target: SwiftUI scenes, AppKit-backed views (grid, table, outline, token field)
├─ Packages/CratesCore/           Swift package, no UI imports
│  ├─ Sources/CratesCore/
│  │  ├─ Storage/                 DatabasePool setup, migrations (Migrations/*.sql), AppStore registry
│  │  ├─ Model/                   File, Root, Volume, Tag, FieldDef, Collection, Kinds
│  │  ├─ Volumes/                 volume identity, bookmarks, VolumeMonitor
│  │  ├─ Indexing/                Walker (getattrlistbulk), Reconciler, RelinkPlanner, ScanCoordinator, FSEventWatcher
│  │  ├─ Query/                   AST, parser, SQL compiler, result sets
│  │  ├─ Tags/                    TagGraph, closure maintenance
│  │  ├─ Thumbnails/              ThumbnailService, disk + memory cache, eviction
│  │  └─ FileOps/                 confirmed operations, trash/rename/move, op log
│  ├─ Sources/crates-bench/       benchmark CLI (replaces the Rust `flib` CLI)
│  └─ Tests/CratesCoreTests/      unit tests, legacy-parity tests, fixtures
├─ Tests/                         app-level tests (UI, integration) only; package tests stay in the package
├─ Resources/                     AppIcon.svg (master icon), asset catalog, Info.plist, entitlements
├─ docs/                          this file, S0-FEASIBILITY.md
└─ legacy/tauri/                  Tauri reference app, retired after S4
```
Folders appear when their first file does; empty placeholders are not committed.
SwiftPM requires a package's tests to live inside the package, which is why package tests and app tests are in different folders.

Concurrency: GRDB `DatabasePool` (WAL; concurrent readers, one serialised writer). Actors: `ScanCoordinator` (one per library),
`ThumbnailService`, `VolumeMonitor`, `FSEventWatcher`, `TagGraph`. View models are `@MainActor @Observable`.
UI updates come from GRDB `ValueObservation` and `AsyncStream`s. Swift 6 language mode.

Platform: macOS 15 or later. Developer ID distribution, not sandboxed, but sandbox-ready: every root stores a security-scoped bookmark.
Development needs Xcode; the Command Line Tools lack the SwiftUI macro plugins (S0).

### 2.3 Where data lives
```
~/Library/Application Support/dev.filelibrary.desktop/
  app.db                         # list of libraries, prefs
  libraries/<library-uuid>/
    library.db                   # all metadata (+ FTS5 tables)
    thumbs/ab/cd/<key>.jpg|png   # sharded thumbnail cache
    backups/library-YYYYMMDD.db  # rolling auto-backups via SQLite online backup API
```
The bundle identifier stays `dev.filelibrary.desktop` so the Swift app finds libraries created by the Tauri app. A library has
**N roots** (folders, possibly on different volumes). Optional later: "portable library" mode that stores `library.db` on the drive itself.

### 2.4 Schema
Defined today by the append-only migrations in `legacy/tauri/crates/core/src/db/schema.rs` (`user_version` = number applied).
In S1 they are copied verbatim into `CratesCore/Storage/Migrations/NNNN.sql`. A parity test keeps the two identical until the
Tauri app retires. S0 verified that GRDB opens Tauri databases unchanged and that Rust reads GRDB-written ones.
GRDB's own `DatabaseMigrator` is **not** used, because it keeps a separate bookkeeping table; the `user_version` runner is.
The SQL below is the design summary; `schema.rs` (later the `.sql` files) is authoritative.

```sql
-- Volumes & roots ---------------------------------------------------------
CREATE TABLE volumes (
  id INTEGER PRIMARY KEY, uuid TEXT UNIQUE NOT NULL,   -- NSURLVolumeUUIDStringKey
  label TEXT, last_mount_path TEXT, is_removable INTEGER, last_seen_at INTEGER);
CREATE TABLE roots (
  id INTEGER PRIMARY KEY, volume_id INTEGER REFERENCES volumes(id),
  rel_path TEXT NOT NULL,          -- path relative to volume mount point
  bookmark BLOB,                   -- security-scoped bookmark (sandbox-ready)
  ignore_rules TEXT, status TEXT NOT NULL DEFAULT 'online'); -- online|offline|missing

-- Files ---------------------------------------------------------------------
CREATE TABLE files (
  id INTEGER PRIMARY KEY,
  root_id INTEGER NOT NULL REFERENCES roots(id),
  rel_path TEXT NOT NULL,          -- NFC-normalised, relative to root
  name TEXT NOT NULL, ext TEXT, kind TEXT,      -- kind = media group: image|video|pdf|…
  uti TEXT,                        -- macOS Uniform Type Identifier
  size INTEGER, mtime INTEGER, btime INTEGER,
  fs_file_id INTEGER,              -- APFS/HFS+ file id (stable across rename/move on same volume)
  quick_hash BLOB,                 -- BLAKE3(size ‖ first 64 KiB ‖ last 64 KiB), lazy
  full_hash BLOB,                  -- optional, for duplicate detection
  width INTEGER, height INTEGER, duration_ms INTEGER,
  status TEXT NOT NULL DEFAULT 'ok',            -- ok|missing|offline|ignored
  added_at INTEGER NOT NULL, indexed_at INTEGER,
  rating INTEGER, note TEXT,
  UNIQUE(root_id, rel_path));
CREATE INDEX files_identity ON files(fs_file_id);
CREATE INDEX files_quick    ON files(quick_hash);
CREATE INDEX files_sort_mod ON files(mtime);

-- Tags (DAG) ----------------------------------------------------------------
CREATE TABLE tags (
  id INTEGER PRIMARY KEY, name TEXT NOT NULL, short_name TEXT,
  color TEXT,                      -- palette token ('red-500') or '#RRGGBB'
  icon TEXT, is_category INTEGER DEFAULT 0, is_hidden INTEGER DEFAULT 0,
  disambig_parent_id INTEGER REFERENCES tags(id), sort_order INTEGER, created_at INTEGER);
CREATE TABLE tag_aliases (tag_id INTEGER REFERENCES tags(id) ON DELETE CASCADE, alias TEXT NOT NULL);
CREATE TABLE tag_edges   (parent_id INTEGER, child_id INTEGER, PRIMARY KEY(parent_id, child_id));
CREATE TABLE tag_closure (ancestor_id INTEGER, descendant_id INTEGER, depth INTEGER,
                          PRIMARY KEY(ancestor_id, descendant_id));   -- includes self (depth 0)
CREATE TABLE file_tags   (file_id INTEGER REFERENCES files(id) ON DELETE CASCADE,
                          tag_id INTEGER REFERENCES tags(id) ON DELETE CASCADE,
                          added_at INTEGER, PRIMARY KEY(file_id, tag_id)) WITHOUT ROWID;
CREATE INDEX file_tags_by_tag ON file_tags(tag_id, file_id);

-- Custom metadata -----------------------------------------------------------
CREATE TABLE field_defs (id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL,
  type TEXT NOT NULL,   -- text|longtext|number|date|bool|url|rating|select|multiselect
  options TEXT);        -- JSON: choices, units, display hints
CREATE TABLE field_values (file_id INTEGER REFERENCES files(id) ON DELETE CASCADE,
  field_id INTEGER REFERENCES field_defs(id) ON DELETE CASCADE,
  v_text TEXT, v_num REAL, v_date INTEGER,       -- exactly one populated, by type
  PRIMARY KEY(file_id, field_id, v_text, v_num, v_date));
CREATE INDEX field_values_num  ON field_values(field_id, v_num);
CREATE INDEX field_values_date ON field_values(field_id, v_date);

-- Collections ---------------------------------------------------------------
CREATE TABLE collections (id INTEGER PRIMARY KEY, name TEXT, parent_id INTEGER,
  kind TEXT NOT NULL,      -- manual|smart
  query TEXT,              -- smart: Query AST as JSON (versioned)
  sort TEXT, icon TEXT, color TEXT);
CREATE TABLE collection_items (collection_id INTEGER, file_id INTEGER, position REAL,
  PRIMARY KEY(collection_id, file_id));

-- Full-text -----------------------------------------------------------------
CREATE VIRTUAL TABLE fts_names   USING fts5(name, rel_path, content='', tokenize='trigram');
CREATE VIRTUAL TABLE fts_content USING fts5(fields, body, content='', tokenize='unicode61 remove_diacritics 2');

-- Thumbnails & audit --------------------------------------------------------
CREATE TABLE thumbs (file_id INTEGER, size_class INTEGER, cache_key TEXT, bytes INTEGER,
  last_used INTEGER, state TEXT, PRIMARY KEY(file_id, size_class));
CREATE TABLE file_op_log (id INTEGER PRIMARY KEY, at INTEGER, op TEXT, payload TEXT, undo TEXT);
```
Design notes:
- **Closure table**: on every edge change, recompute the closure for the affected subtree inside one transaction and
  reject edges that would create a cycle (`child` already an ancestor of `parent`). "Files with tag X or its descendants"
  becomes a single indexed join: `file_tags JOIN tag_closure ON descendant_id = tag_id WHERE ancestor_id = ?`.
- Typed `field_values` columns keep range queries (`rating >= 4`, `date in 2024`) indexable, which a JSON blob would not.
- Contentless FTS5 tables are keyed by `files.id` (rowid) and kept in sync by the GRDB writer.
  The **trigram** tokenizer gives fast substring search on names and paths, which TagStudio does with table scans.

### 2.5 Indexing pipeline
```
 walk (getattrlistbulk, 4 threads) ─► identity ─► reconcile ─► GRDB writer (batched transactions)
                                                      │
                                   enqueue: metadata ▸ quick_hash ▸ thumbs ▸ FTS text
```
1. **Walk** with `getattrlistbulk` (name, type, size, mtime, birthtime, file ID per entry), one directory per task, about 4 threads.
   S0: 42 ms for 100k files, against 751 ms for `FileManager`. Rules match the legacy walker: dotfiles and junk skipped, symlinks skipped,
   packages (`.app`, `.photoslibrary`, …) indexed as one file, other filesystems not entered.
2. **Normalise** every path to NFC at this boundary. Swift `String` equality ignores normalisation, but SQLite's does not.
3. **Reconcile** against `(root_id, rel_path)`: unchanged entries are skipped; changed ones get stats updated and dependents re-queued
   (thumb, text); new ones go to the relink candidates; unseen ones are marked missing (or **offline** if the volume is unmounted).
   A cancelled scan never marks anything missing.
4. **Background jobs** run in priority order: items visible in the grid first. They are resumable and cancellable; progress is an `AsyncStream`.
5. **Live updates**: FSEvents streams per root, debounced (~500 ms), targeted re-stat of the affected paths. The last event ID per root is
   stored, so on launch the stream resumes from it instead of rescanning. A full reconcile runs when history was dropped
   (`MustScanSubDirs`, a changed `FSEventsCopyUUIDForDevice`) and on volume mount.

### 2.6 File identity and relinking
Relink cascade. Each step accepts **only unique 1:1 matches**, and later steps need more user involvement:

| # | Signal | Handles | Auto? |
|---|---|---|---|
| 1 | Same volume + same `fs_file_id` (+ size sanity check) | rename, move within volume, even with edits | yes |
| 2 | `quick_hash` + size | move across volumes, copy to new drive, rename | yes |
| 3 | name + size + mtime | move where IDs/hashes were unavailable | yes |
| 4 | size + mtime | rename + move | yes, flagged for review |
| 5 | name only | moved **and** edited | suggested, user confirms |

External drives:
- Roots are anchored to a **volume UUID**, not a mount path. If `/Volumes/Photos` comes back as `/Volumes/Photos 1`, we
  re-resolve it automatically. Unmounting marks the root `offline` instead of `missing`: files stay visible
  (greyed, thumbnails from cache, metadata searchable), and nothing is deleted.
- Volume mount/unmount/rename comes from `NSWorkspace` notifications (DiskArbitration only if we need pre-unmount callbacks) and triggers a reconcile.
- A root's **security-scoped bookmark** also records the folder's file ID, so resolving it finds a root folder that was renamed or moved on the same volume.
- FSEvents rename events arrive as (old, new) pairs with file IDs, so moves seen while the app runs are relinked directly; the cascade
  handles changes made while it was closed.
- Size + mtime matching uses exact integer milliseconds from `stat`/`getattrlistbulk`. `URLResourceValues` dates are off by 1 ms
  for some files (S0) and must not be used for identity.
- **Manual relink UI**: "Locate root…" re-points a whole root, so every file follows with one action. "Locate file…" handles a single file,
  then offers to apply the same path change to its siblings.

### 2.7 Search and smart collections
**Query AST** (Swift `indirect enum Query: Codable`, stored as versioned JSON in `collections.query`; same JSON shape as planned for Rust):
```
Query = And[Query] | Or[Query] | Not(Query) | Pred
Pred  = Tag{id, include_descendants} | Untagged
      | Text{scope: name|path|content|fields|all, value}
      | Kind{group} | Ext{set} | Size{op, n} | Date{field: added|modified|created, op, value | relative}
      | Field{field_id, op, value} | Rating{op, n} | Dims{…} | Duration{…}
      | InCollection{id} | Status{ok|missing|offline} | Root{id}
```
- **Text syntax** (our own grammar, hand-written recursive-descent parser):
  `cat #animals -#archived kind:image size>2mb added:<30d rating>=4 "exact phrase" field:client=acme (a OR b)`.
  The toolbar search field shows tags and kinds as search tokens (`.searchable(text:tokens:)`) with autocomplete.
- **Rule builder UI** (Eagle/Finder-style "match all/any of" rows) edits the *same AST*, so a search can be saved as a smart collection in one click.
  Relative dates (`last 30 days`) are stored symbolically and evaluated at query time.
- **Compiler**: AST → parameterised SQL (never string-concatenated values). Tag-all-of uses an intersect or `HAVING COUNT`
  over the closure join. Text predicates go to `fts_names MATCH ?` / `fts_content MATCH ?`. Ranking is bm25 when there's a text term,
  otherwise the chosen sort.
- **Result sets**: a query first returns the full ordered list of file IDs (25.6k IDs in 6.7 ms in S0; 100k ≈ 800 KB); row
  details are then fetched by ID in pages for the visible range. Selection is a set of IDs, so it survives re-sorting and live updates.
- **Instant search**: debounce 80 ms. Stale queries are cancelled (Swift task cancellation → GRDB/`sqlite3_interrupt`).
- Tag autocomplete is served from an in-memory `TagIndex` (names, aliases, closure) held by the `TagGraph` actor and rebuilt incrementally on tag edits.
  It is like TagStudio's tag cache, but ours.

Performance target: < 50 ms for typical queries on 250k files on an M-series Mac. Benchmarks live in `crates-bench` (CratesCore).

### 2.8 Thumbnails and previews
**Generation:** `QLThumbnailGenerator` covers images (including HEIC/RAW), PDF, video, Office/iWork, fonts, 3D and any type with an
installed Quick Look extension. Requests ask for all representation types, so a cell shows the type icon at once (0.1–0.3 ms in S0)
and the real thumbnail when ready (9–11 ms p50). Four to six requests run in flight (throughput stops improving at 8). Requests for cells that
scroll away are cancelled. Fallback: the Finder icon.

**Size classes:** grid = 2× the cell size in pixels (about 288×240 px, about 270 KB decoded); large = 1280 px for the inspector.
(S0: 512 px grid thumbnails decode to about 1 MB each.)

**Cache:** memory `NSCache` of decoded `CGImage`s (budget about 256 MB), then disk `thumbs/ab/cd/<key>.jpg|png`, where
`key = SHA-256(file_id, size, mtime, size_class, generator_version)`. Disk hits are decoded off the main thread
(`kCGImageSourceShouldCacheImmediately`; 0.5 ms p50). The `thumbs` table tracks bytes and last use for per-file LRU eviction under
a user budget (default 2 GB). Failures are recorded with the generator version, so an upgrade retries them.

**Previews:** `QLPreviewView` in the inspector and `QLPreviewPanel` on Space (any type), `PDFView` (PDFKit), `AVPlayerView` (AVKit),
and plain text or Markdown rendered natively.

### 2.9 User interface
- **Window:** `NavigationSplitView` (sidebar, content, `.inspector`), unified toolbar, `.searchable` with tokens, commands and menus.
- **Grid:** `NSCollectionView` in `NSViewRepresentable` with a custom O(1) layout (uniform grid; justified rows from stored aspect ratios).
  Cells are AppKit with layer-backed images, never `NSHostingView` per cell. S0: 0 dropped frames at 100k and 1M items, p95
  main-thread work 1–2 ms per frame, against 6–9 ms for SwiftUI `LazyVGrid`.
- **List:** view-based `NSTableView` with sortable columns over the same result set.
- **Sidebar tag tree:** `NSOutlineView` (drag-to-nest; a tag with several parents appears under each). Tag entry: `NSTokenField`.
- **Inspector:** SwiftUI forms for fields (multi-edit shows "Mixed"); every edit goes through `UndoManager`.
- Drag files out to Finder and other apps, and drop in to add roots. Quick Look on Space. Keyboard-first navigation.

### 2.10 Safety model
- `CratesCore` opens user files read-only. `FileOps` is the only exception, and its API takes a `ConfirmedOp` value that only the
  confirmation flow can create.
- Operations: rename, move, trash (`FileManager.trashItem`, never `unlink`), reveal in Finder, open with the default app.
  Each is journaled in `file_op_log` with its inverse, and undone through `UndoManager`.
- Nothing is written into user folders unless "portable library" mode or beside-file sidecars are explicitly enabled.
- `library.db` is backed up daily and before every migration.

### 2.11 Dependencies
Apple frameworks: SwiftUI, AppKit, QuickLookThumbnailing, Quartz (Quick Look UI), PDFKit, AVKit, ImageIO, UniformTypeIdentifiers,
CoreServices (FSEvents), CryptoKit. Third party: **GRDB** (MIT) only. System SQLite (3.54 on macOS 27; ≥ 3.43 needed for
`contentless_delete`). A bundled SQLite build is an option if a supported OS ships an older one.

---

## Part 3: Delivery plan

### 3.1 Done in the Tauri app (legacy reference)
| Milestone | Scope | Measured |
|---|---|---|
| M0 Skeleton | Libraries, schema, UI shell | |
| M1 Index | Roots, volumes, walker, reconcile, relink, progress | 100k files: first scan 1.2 s, rescan 0.13 s, page query 4–16 ms |
| M2 Grid | QuickLook thumbnails, cache + eviction, virtualised grid and list, inspector | ~38 ms per render, 0.4 ms per cached read |

### 3.2 Native milestones
| # | Milestone | Scope | Done when |
|---|---|---|---|
| **S0** ✅ | Feasibility spikes | Grid, thumbnails, GRDB compatibility, scanning, memory | All gates passed (see S0-FEASIBILITY.md) |
| S1 | Core foundation | `CratesCore` package, GRDB pool, `.sql` migrations + parity test, AppStore registry, models, ported tests, CI | Swift opens, creates and lists libraries that the Tauri app can also open |
| S2 | Volumes, scanner, relink | Volume identity, bookmarks, getattrlistbulk walker, NFC paths, reconcile, relink planner, `crates-bench` | Parity tests: identical DB dumps to Rust on all fixtures; benchmarks recorded |
| S3 | App shell | NavigationSplitView, sidebar, library picker, add folder, scan progress, menus | Create a library, add folders, watch them scan |
| S4 | Grid, list, thumbnails = **M2 parity** | Result sets, NSCollectionView grid, NSTableView list, ThumbnailService, inspector basics, Space Quick Look, drag out | Smooth at 100k; offline drives show cached thumbnails → **Tauri app frozen and archived** |
| S5 | Tags (M3) | Tag CRUD, colours, aliases, closure, NSOutlineView tree, token-field tagging, drag-to-tag, undo | Searching a parent tag returns descendants' files |
| S6 | Search (M4) | AST, parser, compiler, FTS5, search tokens, sort modes, live observation | < 50 ms on 250k files |
| S7 | Fields and collections (M5) | Field defs and values, manual and smart collections, rule builder, justified layout | Saved search ↔ smart collection round-trips |
| S8 | Previews (M6) | QLPreviewView, PDFKit, AVKit, text | Every type previews or falls back to Quick Look |
| S9 | Robustness (M7) | FSEvents resume, mount monitor, relink UI, backups, FileOps + undo | Unplug/replug keeps tags; files moved while closed relink without a full rescan |
| S10 | Content search (M8) | Text extraction, `fts_content`, duplicate finder | Find a PDF by a sentence inside it |
| S11 | Interop (M9) | XMP/JSON sidecars, portable libraries, Core Spotlight, App Intents | Tags round-trip into Lightroom via XMP |

### 3.3 Migration rules
- Each milestone starts only after the previous one has been reviewed.
- The schema is the contract: migrations stay append-only and identical in both apps until S4.
- Parity is checked by tests: fixture folders are scanned by both implementations and the database dumps compared.
- Every Rust test gets a Swift counterpart before its feature counts as done.
- `library.db` is backed up before the Swift app first opens it. The thumbnail cache is regenerated (new generator version).
- After S4 the Tauri app is tagged and removed from `main`; its history stays in git.
- S0 spike code is archived at tag `s0-spikes` and is not part of `main`.

---

## Decisions (2026-12-13)
1. **Distribution: direct download (notarised, Developer ID DMG) first.** No sandbox, so FSEvents, QuickLook, external drives
   and an optional ffmpeg sidecar all work without entitlement friction. The code stays **sandbox-ready**: every root stores a
   security-scoped bookmark from day 1, so a Mac App Store build stays possible later.
2. **Portable libraries: later (M9).** The schema already anchors roots to volume UUIDs with relative paths, so moving
   `library.db` onto a drive later needs no migration.
3. **Import: index-in-place is the default and the only v1 mode.** An Eagle-style "copy into a managed folder" comes in M9 as an
   explicit `file_ops` action with a confirmation sheet. Originals are copied, never moved.
4. **Sidecar export: yes.** It is opt-in and per-library:
   - **Export folder mode (default):** writes `<export>/<root>/<rel_path>.xmp` + `.json` mirrors. User folders are untouched.
   - **Beside-file mode:** writes `photo.jpg.xmp` next to the original. It needs an explicit per-root permission grant, and the setting shows a warning.
   - XMP uses standard keys so other apps read it: `dc:subject` (flat tags), `lr:hierarchicalSubject`
     (`Animals|Mammals|Cat` paths from the tag DAG), `xmp:Rating`, `dc:description`. Custom fields go in our own namespace.
   - JSON sidecars carry everything (tag ids, colours, fields, collections membership) for lossless re-import.

## Decisions (2026-12-14)
1. **Rebuild natively** in Swift/SwiftUI/AppKit with GRDB, using a parallel migration: the Tauri app stays as the reference until M2 parity (S4).
2. **Product name: Crates.** The repository lives at `~/Documents/Study/Projects/Crates`. The bundle identifier and data location are unchanged.
3. **Grid: NSCollectionView** (S0: 3–5× less main-thread work than LazyVGrid at equal smoothness).
4. **Scanner: getattrlistbulk**; file identity uses exact integer timestamps; paths are NFC-normalised.
5. **Migrations: `user_version` runner over `.sql` files**, not GRDB's migrator, so both apps agree on the version.
6. **Minimum macOS 15.** Xcode is required for development.

## UI direction: current Apple Human Interface Guidelines
- **Native window chrome**: the system draws it (unified toolbar, sidebar material, current macOS glass controls), so it follows
  each macOS release without imitation.
- **Three-pane layout** like Finder/Photos: source-list sidebar · content · inspector (toggle ⌥⌘I).
- **System typography and colour**: SF Pro (system font), semantic label/fill/separator colours, follows the
  system accent colour and Light/Dark appearance automatically. Tag colours use Apple's system palette
  (red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray).
- **Motion and density**: 13 px body text, 28 px sidebar rows, 8–12 px continuous corner radii, subtle spring transitions,
  honours Reduce Motion / Reduce Transparency.
- **Keyboard-first**: ⌘F search, Space QuickLook, ⌘1/⌘2 grid/list, ⌘+/⌘− zoom, ⌘K command palette.
