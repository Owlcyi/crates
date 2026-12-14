# Crates: Architecture

Status: v0.5 (2026-12-14) · **Native macOS app** · S0–S3 complete
Stack: Swift 6 · SwiftUI + AppKit · Swift Concurrency · GRDB on SQLite (FTS5). Planned: QuickLookThumbnailing, FSEvents.

This is the single architecture reference for Crates. Related documents:
- [S0-FEASIBILITY.md](S0-FEASIBILITY.md): measured results of the native feasibility spikes
- [RECOVERY.md](RECOVERY.md): where backups are kept and how to restore a library from one
- [../legacy/tauri/HOW-IT-WORKS.md](../legacy/tauri/HOW-IT-WORKS.md): user and developer guide for the legacy Tauri app (M0–M2)

Crates is a native macOS application designed from scratch. An earlier Tauri 2 + React + Rust app (milestones M0–M2) is kept
in `legacy/tauri/` as a **reference and a source of data-compatibility requirements**, not as a blueprint: Crates reads and
writes the same database format, but its architecture is its own (see [Direction](#direction-2026-12-14)). Part 1 (research)
and the database schema carry over unchanged.

---

## Part 1: What TagStudio does (research notes)

Source studied: `TagStudioDev/TagStudio` @ `9b155ca` (Dec 2026). Python + PySide6 (Qt) + SQLAlchemy on SQLite.

**Licensing note:** the repo is GPL-3.0 overall, but files carry per-file SPDX headers and some core modules
(sync, scanners, ignore, tag cache, file renderer) are marked MIT. We still copy **no code from either**.
Everything below is a description of behaviour; Crates is designed and written from scratch in Swift.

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

## Part 2: Architecture

Part 2 is the target design. What exists today is the storage layer, the library registry, backups, volumes, the scanner
(S1–S2) and the app shell (S3): sections 2.2–2.6, 2.9 and 2.10 mark what is implemented, and the S2 and S3 notes describe it.
Everything not marked as implemented is planned, with the milestone that delivers it.

### 2.1 Guiding principles
1. **Originals are sacred.** The core opens user files read-only. Only the planned `FileOps` module (S9) will be able to
   change the file system: every change an explicit, user-confirmed operation (rename, move, trash), logged and undoable.
   Deletion always goes to the Trash.
2. **Local-first, single file of truth.** One SQLite DB per library, WAL mode. No network.
3. **CratesCore owns the data; the app owns pixels.** Indexing, querying, thumbnailing and file operations live in the
   `CratesCore` package, which has no UI dependencies and is tested on its own. Views ask for ID lists and small models.
4. **One query engine.** Search bar, filter UI and smart collections all compile to the same `Query` AST, which compiles to SQL.
5. **One schema, two apps (until S4).** The Swift app and the legacy Tauri app read and write the same `library.db` format.

### 2.2 Project layout
What exists now (S3):
```
Crates/
├─ Crates.xcodeproj               Xcode project: the Crates app target and a shared scheme (no test targets yet)
├─ App/                           App target (SwiftUI)
│  ├─ CratesApp.swift               the window scene (one window per library) and its commands
│  ├─ Assets.xcassets               app icon (rendered from Resources/AppIcon.svg) and accent colour
│  ├─ Models/                       LibraryStore (registry, open libraries), LibraryModel (one library: roots,
│  │                                scans, cached folder listings), BrowserModel (one window: place, history,
│  │                                listing, selection, sort, filter, inspector subject)
│  ├─ Commands/                     CratesCommands: File, Go and Library menus through focused values
│  ├─ Views/                        MainWindow (window states, library dialogs), LibraryPickerView, BrowserView
│  │                                (split view, toolbar), Sidebar/, Overview/, Browser/ (folder table, banners,
│  │                                path bar), Inspector/
│  └─ Support/                      Presentation: kind names, symbols and tints, Finder icons, the library mark
├─ Packages/CratesCore/           Swift package, no UI imports
│  ├─ Sources/CratesCore/
│  │  ├─ Library.swift              an open library: roots, adding folders, statistics, folder listings, its indexer
│  │  ├─ CratesError.swift, Logging.swift
│  │  ├─ Storage/                   DatabaseFactory, Migrator + Migrations/*.sql, LibraryRegistry, DatabaseBackup
│  │  ├─ Model/                     LibrarySummary (+ LibraryListing), LibraryRoot (+ LibraryStatistics), ScanProgress,
│  │  │                             FolderLocation (+ NavigationHistory), FolderContents (FolderSummary, FileItem)
│  │  ├─ Volumes/                   VolumeLocator: volume identity, mount lookup, bookmarks
│  │  └─ Indexing/                  DirectoryWalker, IndexingRules, FileClassifier, ChangeDetector, IndexWriter, LibraryIndexer
│  └─ Tests/CratesCoreTests/      unit, scanner, folder browsing, backup, legacy-compatibility and opt-in benchmark
│                                   tests; Fixtures/tauri-v2
├─ Resources/                     AppIcon.svg (master icon)
├─ Tools/legacy-check/            Rust tool: builds legacy fixtures, reads Swift-written data back, compares scanners
├─ docs/                          ARCHITECTURE.md (this file), RECOVERY.md, S0-FEASIBILITY.md
└─ legacy/tauri/                  Tauri reference app, retired after S4
```
Planned additions, created with their milestone (empty placeholder folders are not committed):
`CratesCore/Query/` (S6: AST, parser, SQL compiler, result sets), `CratesCore/Tags/` (S5: `TagGraph`, closure maintenance),
`CratesCore/Thumbnails/` (S4: `ThumbnailService`, caches), `CratesCore/FileOps/` (S9: confirmed operations, op log),
`Volumes/VolumeMonitor` and `Indexing/FSEventWatcher` (S9), app-level tests in a root `Tests/` folder, and entitlements in
`Resources/`. SwiftPM requires a package's tests to live inside the package, which is why package tests
and future app tests are in different folders.

Concurrency, as implemented:
- **Database:** GRDB `DatabaseQueue` for `app.db`, `DatabasePool` for each `library.db` (WAL: concurrent readers, one
  serialised writer). Writes are batched transactions.
- **Scanning:** `LibraryIndexer` is an actor holding only the set of roots being scanned, so a second scan of the same root is
  refused while different roots scan in parallel. The work runs in `ScanPipeline.run`, a `@concurrent` function off every
  actor; `DirectoryWalker` reads up to 4 directories at once in a `TaskGroup` and streams them as an `AsyncThrowingStream`.
  Cancelling the caller's task cancels the walk and the writer.
- **App:** models (`LibraryStore`, `LibraryModel`, `BrowserModel`) are `@MainActor @Observable`. Blocking registry calls run
  in a `@concurrent` helper; folder listings are async GRDB reads; scan progress reaches the main actor through an
  `AsyncStream`.
- Swift 6 language mode throughout.

Planned (S4–S9): `ThumbnailService`, `VolumeMonitor`, `FSEventWatcher` and `TagGraph` actors, and live UI updates through
GRDB `ValueObservation`.

Platform: macOS 15 or later. Developer ID distribution, not sandboxed. Every root stores a bookmark (S2); a sandboxed build
would make it security-scoped.
Development needs Xcode; the Command Line Tools lack the SwiftUI macro plugins (S0).

### 2.3 Where data lives
```
~/Library/Application Support/dev.filelibrary.desktop/
  app.db                         # list of libraries, prefs
  libraries/<library-uuid>/
    library.db                   # all metadata (+ FTS5 tables)
    thumbs/ab/cd/<key>.jpg|png   # thumbnail cache (written by the legacy app; Crates from S4)
    backups/library-YYYYMMDD-HHMMSSZ.db   # verified copies, made before Crates writes (see S2 notes)
  backups/app-YYYYMMDD-HHMMSSZ.db         # the same for app.db
```
The data folder stays `dev.filelibrary.desktop/` so the Swift app finds libraries created by the Tauri app; the bundle identifier
is `dev.filelibrary.crates` (S2), and the folder is named explicitly in code rather than derived from it. A library has
**N roots** (folders, possibly on different volumes). Optional later: "portable library" mode that stores `library.db` on the drive itself.

### 2.4 Schema
The schema is the append-only migration files in `CratesCore/Storage/Migrations/` (`app-NNNN.sql`, `library-NNNN.sql`;
`user_version` = number applied). They are byte-for-byte the legacy app's migrations, and a parity test keeps them identical
until the legacy app retires (S4); after that they evolve with Crates. S0 and S1 verified that Crates opens legacy databases
unchanged and that the legacy core reads Crates-written ones. GRDB's own `DatabaseMigrator` is **not** used, because it keeps a
separate bookkeeping table; the `user_version` runner is.
The SQL below is an abridged design summary (some columns, defaults and index names differ); the `.sql` files are authoritative.

```sql
-- Volumes & roots ---------------------------------------------------------
CREATE TABLE volumes (
  id INTEGER PRIMARY KEY, uuid TEXT UNIQUE NOT NULL,   -- NSURLVolumeUUIDStringKey
  label TEXT, last_mount_path TEXT, is_removable INTEGER, last_seen_at INTEGER);
CREATE TABLE roots (
  id INTEGER PRIMARY KEY, volume_id INTEGER REFERENCES volumes(id),
  rel_path TEXT NOT NULL,          -- path relative to volume mount point
  bookmark BLOB,                   -- folder bookmark (security-scoped once sandboxed)
  ignore_rules TEXT, status TEXT NOT NULL DEFAULT 'online'); -- online|offline|missing

-- Files ---------------------------------------------------------------------
CREATE TABLE files (
  id INTEGER PRIMARY KEY,
  root_id INTEGER NOT NULL REFERENCES roots(id),
  rel_path TEXT NOT NULL,          -- relative to root, bytes exactly as the file system returns them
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
- Contentless FTS5 tables are keyed by `files.id` (rowid); `fts_names` is kept in sync by `IndexWriter` (S2).
  The **trigram** tokenizer gives fast substring search on names and paths, which TagStudio does with table scans.

### 2.5 Indexing pipeline
Implemented in S2 (details and measurements in the [S2 notes](#s2-notes-2026-12-14)):
```
VolumeLocator ─► DirectoryWalker ─► ChangeDetector ─► IndexWriter (batched transactions)
 (find root)     (getattrlistbulk,   (pure: updates,    (files + fts_names together;
                  4 dirs at once)     moves, additions,   missing marked last)
                                      missing)
```
1. **Locate** the root by volume UUID at any mount point, falling back to its bookmark. An unmounted volume marks the root and
   its files `offline`; a vanished folder marks the root `missing` and its files `offline`.
2. **Walk** with `getattrlistbulk` (name, type, size, mtime, birthtime, file ID per entry), up to 4 directories at once.
   `IndexingRules` match the legacy walker where a shared database needs it: dotfiles and junk skipped, symlinks skipped,
   packages (`.app`, `.photoslibrary`, …) indexed as one file, other file systems not entered. Junk-named folders such as
   `$RECYCLE.BIN` are not entered (an improvement).
3. **Keep names byte-exact** (replaces the earlier NFC plan). The legacy scanner stores names as the file system returns
   them, so normalising would make both apps rewrite each other's rows. Swift `String` equality ignores normalisation and
   SQLite's does not, so the scanner compares paths by their UTF-8 bytes (`PathKey`).
4. **Detect changes** against `(root_id, rel_path)` in `ChangeDetector`: unchanged entries are skipped, changed ones updated,
   vanished rows matched to new files by the relink cascade (2.6), and the rest marked missing. Files below an unreadable
   folder are left alone.
5. **Write** with `IndexWriter`: batches of 2,000 per transaction, kind and UTI from `FileClassifier`, missing marks in the
   final transaction, so a cancelled or failed scan never marks anything missing.

Planned:
- **Background jobs** (S4–S10): metadata, `quick_hash`, thumbnails and content text, queued after a scan in priority order
  (items visible in the grid first), resumable and cancellable, progress as an `AsyncStream`.
- **Live updates** (S9): FSEvents streams per root, debounced (~500 ms), targeted re-stat of the affected paths. The last event
  ID per root is stored, so on launch the stream resumes from it instead of rescanning. A full scan runs when history was
  dropped (`MustScanSubDirs`, a changed `FSEventsCopyUUIDForDevice`) and on volume mount.

### 2.6 File identity and relinking
Relink cascade. Each step accepts **only unique 1:1 matches**, and later steps need more user involvement:

| # | Signal | Handles | Auto? | Status |
|---|---|---|---|---|
| 1 | Same volume + same `fs_file_id` (+ same name or size) | rename, move within volume, even with edits | yes | implemented (S2) |
| 2 | `quick_hash` + size | move across volumes, copy to new drive, rename | yes | planned (S9) |
| 3 | name + size + mtime | move where IDs/hashes were unavailable | yes | implemented (S2) |
| 4 | size + mtime, files ≥ 4 KB | rename + move | yes (review flag planned) | implemented (S2) |
| 5 | name only | moved **and** edited | suggested, user confirms | planned (S9) |

External drives:
- Roots are anchored to a **volume UUID**, not a mount path. If `/Volumes/Photos` comes back as `/Volumes/Photos 1`, we
  re-resolve it automatically. Unmounting marks the root `offline` instead of `missing`: files stay visible
  (their rows, tags and fields are kept; greyed cached thumbnails once S4 adds them), and nothing is deleted.
  Implemented in S2: a scan finds the volume at its new mount point; tested with a detached and reattached disk image.
- Planned (S9): volume mount/unmount/rename comes from `NSWorkspace` notifications (DiskArbitration only if we need
  pre-unmount callbacks) and triggers a scan. Until then, scans run when the user asks.
- A root's **bookmark** also records the folder's file ID, so resolving it finds a root folder that was renamed or moved on
  the same volume (implemented in S2; security-scoped once the app is sandboxed).
- Planned (S9): FSEvents rename events arrive as (old, new) pairs with file IDs, so moves seen while the app runs are relinked
  directly; the cascade handles changes made while it was closed.
- Size + mtime matching uses exact integer milliseconds from `stat`/`getattrlistbulk`. `URLResourceValues` dates are off by 1 ms
  for some files (S0) and must not be used for identity.
- **Manual relink UI** (planned, S9): "Locate root…" re-points a whole root, so every file follows with one action. "Locate file…" handles a single file,
  then offers to apply the same path change to its siblings.

### 2.7 Search and smart collections
*Planned (S6–S7). Today the schema's `fts_names` table is kept up to date by the scanner.*

**Query AST** (Swift `indirect enum Query: Codable`, stored as versioned JSON in `collections.query`):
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

Performance target: < 50 ms for typical queries on 250k files on an M-series Mac. Scan benchmarks exist as opt-in package tests
(`ScanBenchmarkTests`); query benchmarks will join them.

### 2.8 Thumbnails and previews
*Planned (S4, S8). The design is backed by S0 measurements.*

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
*Today (S3): one window per library with a sidebar (library switcher, overview, lazy folder tree), a library overview, a
folder browser (SwiftUI `Table` of subfolders and files, sortable, filtered by the toolbar search field), an inspector, a
library picker, and menus; see the S3 notes. The grid, `NSTableView` list, thumbnails and tag tree below are the target
design (S4–S5); S4 replaces the S3 table with the result-set list.*

- **Window:** `NavigationSplitView` (sidebar, content, `.inspector`), unified toolbar, `.searchable` with tokens, commands and menus.
- **Grid:** `NSCollectionView` in `NSViewRepresentable` with a custom O(1) layout (uniform grid; justified rows from stored aspect ratios).
  Cells are AppKit with layer-backed images, never `NSHostingView` per cell. S0: 0 dropped frames at 100k and 1M items, p95
  main-thread work 1–2 ms per frame, against 6–9 ms for SwiftUI `LazyVGrid`.
- **List:** view-based `NSTableView` with sortable columns over the same result set.
- **Sidebar tag tree:** `NSOutlineView` (drag-to-nest; a tag with several parents appears under each). Tag entry: `NSTokenField`.
- **Inspector:** SwiftUI forms for fields (multi-edit shows "Mixed"); every edit goes through `UndoManager`.
- Drag files out to Finder and other apps, and drop in to add roots. Quick Look on Space. Keyboard-first navigation.

### 2.10 Safety model
- `CratesCore` never writes to user folders: the scanner only reads directory metadata (implemented). The planned `FileOps`
  module (S9) will be the only exception, and its API takes a `ConfirmedOp` value that only the confirmation flow can create.
- Planned operations: rename, move, trash (`FileManager.trashItem`, never `unlink`), reveal in Finder, open with the default app.
  Each is journaled in `file_op_log` with its inverse, and undone through `UndoManager`.
- Nothing is written into user folders unless "portable library" mode or beside-file sidecars are explicitly enabled.
- `library.db` and `app.db` are backed up before Crates first writes to them, then at most once a day (verified copies, never
  overwritten or deleted by Crates; implemented in S2). Restore procedure: [RECOVERY.md](RECOVERY.md).

### 2.11 Dependencies
Used today: SwiftUI, Foundation, UniformTypeIdentifiers, os (logging) and **GRDB** (MIT), the only third-party dependency.
Planned additions are Apple frameworks only: AppKit views, QuickLookThumbnailing, Quartz (Quick Look UI), PDFKit, AVKit, ImageIO,
CoreServices (FSEvents), CryptoKit. System SQLite (3.54 on macOS 27; ≥ 3.43 needed for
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
| **S1** ✅ | Core foundation | `CratesCore` package, GRDB pool, `.sql` migrations + parity test, `LibraryRegistry`, models, ported tests (CI not set up yet) | Swift opens, creates and lists libraries that the Tauri app can also open |
| **S2** ✅ | Volumes, scanner, relink, backups | Volume identity, bookmarks, getattrlistbulk walker, byte-exact paths, change detection, relink planner, verified backups, benchmarks | Parity: identical rows to Rust on generated fixtures; benchmarks recorded (see S2 notes) |
| **S3** ✅ | App shell and navigation | NavigationSplitView, sidebar with library switcher and folder tree, overview, folder browser, inspector, library picker, menus, back/forward | One window to create a library, add folders, watch them scan and browse what was indexed (see S3 notes) |
| S4 | Grid, list, thumbnails = **M2 parity** | Result sets, NSCollectionView grid, NSTableView list, ThumbnailService, inspector basics, Space Quick Look, drag out | Smooth at 100k; offline drives show cached thumbnails → **Tauri app frozen and archived** |
| S5 | Tags (M3) | Tag CRUD, colours, aliases, closure, NSOutlineView tree, token-field tagging, drag-to-tag, undo | Searching a parent tag returns descendants' files |
| S6 | Search (M4) | AST, parser, compiler, FTS5, search tokens, sort modes, live observation | < 50 ms on 250k files |
| S7 | Fields and collections (M5) | Field defs and values, manual and smart collections, rule builder, justified layout | Saved search ↔ smart collection round-trips |
| S8 | Previews (M6) | QLPreviewView, PDFKit, AVKit, text | Every type previews or falls back to Quick Look |
| S9 | Robustness (M7) | FSEvents resume, mount monitor, relink UI, backup retention and restore UI, FileOps + undo | Unplug/replug keeps tags; files moved while closed relink without a full rescan |
| S10 | Content search (M8) | Text extraction, `fts_content`, duplicate finder | Find a PDF by a sentence inside it |
| S11 | Interop (M9) | XMP/JSON sidecars, portable libraries, Core Spotlight, App Intents | Tags round-trip into Lightroom via XMP |

### 3.3 Rules while both apps exist
- Each milestone starts only after the previous one has been reviewed.
- The schema is the contract: migrations stay append-only and identical in both apps until S4.
- Parity is checked by tests: fixture folders are scanned by both implementations and the rows compared
  (`Tools/legacy-check/compare-scans.sh`).
- Behaviour of the legacy app that Crates keeps is covered by Swift tests; deliberate differences are documented (see the S2 notes).
- `library.db` and `app.db` are backed up before the Swift app first writes to them (implemented in S2). The thumbnail cache
  will be regenerated (new generator version).
- After S4 the Tauri app is tagged and removed from `main`; its history stays in git.
- S0 spike code is archived at the local tag `s0-spikes` (not published) and is not part of `main`.

---

## Decisions (2026-12-13)
1. **Distribution: direct download (notarised, Developer ID DMG) first.** No sandbox, so FSEvents, QuickLook, external drives
   and an optional ffmpeg sidecar all work without entitlement friction. The code stays **sandbox-ready**: every root stores a
   bookmark from day 1 (S2), which a sandboxed build would make security-scoped, so a Mac App Store build stays possible later.
2. **Portable libraries: later (M9, native milestone S11).** The schema already anchors roots to volume UUIDs with relative paths, so moving
   `library.db` onto a drive later needs no migration.
3. **Import: index-in-place is the default and the only v1 mode.** An Eagle-style "copy into a managed folder" comes in M9 (S11) as an
   explicit `file_ops` action with a confirmation sheet. Originals are copied, never moved.
4. **Sidecar export: yes.** It is opt-in and per-library:
   - **Export folder mode (default):** writes `<export>/<root>/<rel_path>.xmp` + `.json` mirrors. User folders are untouched.
   - **Beside-file mode:** writes `photo.jpg.xmp` next to the original. It needs an explicit per-root permission grant, and the setting shows a warning.
   - XMP uses standard keys so other apps read it: `dc:subject` (flat tags), `lr:hierarchicalSubject`
     (`Animals|Mammals|Cat` paths from the tag DAG), `xmp:Rating`, `dc:description`. Custom fields go in our own namespace.
   - JSON sidecars carry everything (tag ids, colours, fields, collections membership) for lossless re-import.

## Decisions (2026-12-14)
1. **Build Crates natively** in Swift/SwiftUI/AppKit with GRDB. The Tauri app stays usable as the reference until Crates reaches
   M2 parity (S4); see [Direction](#direction-2026-12-14) for how it is used.
2. **Product name: Crates**, for the app and the repository. The data location is unchanged; the bundle identifier became `dev.filelibrary.crates` in S2.
3. **Grid: NSCollectionView** (S0: 3–5× less main-thread work than LazyVGrid at equal smoothness).
4. **Scanner: getattrlistbulk**; file identity uses exact integer timestamps. ~~Paths are NFC-normalised~~: superseded in
   S2, paths are stored byte-exact (see S2 notes).
5. **Migrations: `user_version` runner over `.sql` files**, not GRDB's migrator, so both apps agree on the version.
6. **Minimum macOS 15.** Xcode is required for development.

## S1 notes (2026-12-14)
1. **Opening never migrates; listing never writes data.** `DatabaseFactory` opens, `Migrator` migrates, `LibraryRegistry`
   decides when. Opening is still not a read-only open: GRDB's WAL setup can create and drop a table, and SQLite creates
   `-wal`/`-shm` files. Apple's SQLite can't open a WAL database read-only when its `-shm` file is missing (Rust's bundled
   SQLite can), so listing uses a normal connection that only runs `SELECT`s.
2. **Problems are reported, not hidden.** Each listed library carries a status: available (with counts), missing, newer
   schema, or unreadable (with the reason). The Tauri app shows zero counts in every such case. Opening refuses a missing,
   unreadable or emptied `library.db` instead of recreating an empty library, which the Tauri app would do.
3. **Per-connection settings are set on every connection** through GRDB's `prepareDatabase`, because GRDB itself sets
   `synchronous` only on the WAL writer and gives pool readers a 10 s busy timeout.
4. **Debug builds never use the default data location**: they need `-CratesDataDirectory`.
5. **Library names are limited to 120 Unicode scalars**, as Rust counts `chars()`, not 120 grapheme clusters.
6. **Fixture:** `Packages/CratesCore/Tests/CratesCoreTests/Fixtures/tauri-v2` was written by the legacy core itself (via `Tools/legacy-check`)
   from generated files, then anonymised and vacuumed.

## Direction (2026-12-14)
Crates is a new native macOS application, designed from scratch. The Tauri/Rust app is a **reference and a source of data
compatibility requirements**, not an architectural blueprint. Its algorithms are reused only where they are the right answer,
its limitations are fixed rather than reproduced, and compatibility is kept exactly where a shared database requires it.

## S2 notes (2026-12-14)

### Scanner architecture
```
LibraryIndexer (actor) ── claims a root, refuses a second scan of it
   └─ ScanPipeline.run (@concurrent, off every actor)
        1. VolumeLocator.locate ── volume UUID → mount point; else bookmark; else offline / folder missing
        2. snapshot of the root's rows (one read)
        3. DirectoryWalker ──AsyncThrowingStream<DirectoryListing>──► ChangeDetector.observe
              getattrlistbulk, 4 directories at once (TaskGroup), IndexingRules decide what counts
        4. ChangeDetector.plan ── updates · moves (relink) · additions · missing   (pure, no I/O)
        5. IndexWriter.apply ── batches of 2 000 per transaction; FileClassifier per extension; missing marked last
```
Each component has one job and is tested on its own: `IndexingRules` (what is a library file, extensions),
`FileClassifier` (kind + UTI), `DirectoryWalker` (file system only), `ChangeDetector` (pure value logic),
`IndexWriter` (database only), `VolumeLocator` (volumes and bookmarks). `Library` is the public entry point
(`roots()`, `addRoot(at:)`, `statistics()`, `indexer.scan(rootID:progress:)`).

Concurrency: the actor holds only the set of running scans, so it is never blocked; the walk, comparison and writes run in the
`@concurrent` pipeline. Directory reads block in the kernel, so at most 4 run at once, leaving Swift's cooperative threads free.
Cancellation flows from the caller's task into the stream (its `onTermination` cancels the walk) and the writer
(`Task.checkCancellation()` before every batch). Progress is delivered at most every 100 ms.

### Failure behaviour
- **Unreadable folder**: reported (`unreadableFolders`); files the index knows below it are left as they are, not marked missing.
- **Volume not mounted**: root `offline`, its files `offline`; nothing else changes. Found again by UUID at any mount point.
- **Root folder gone** (volume mounted): root `missing`, files `offline`. A renamed or moved root is found through its bookmark,
  and the stored path and bookmark are updated.
- **Cancelled walk**: writes no file rows. **Cancelled or failed save**: committed batches stay, the failing batch rolls back
  whole (file row and search entry together), and no file is ever marked missing; the next scan completes the work.
- **Names that aren't UTF-8** can't be stored as TEXT and are counted as `skippedEntries`.

### Backups and recovery
- Made by `DatabaseBackup` before the first connection that can write: `LibraryRegistry.init` for an existing `app.db`,
  `LibraryRegistry.openLibrary` for `library.db` (after checking it, before migrating). If no backup can be made, the call
  throws `backupFailed` and nothing is written.
- Method: SQLite's online backup API (so rows still in the `-wal` file are included) into `<name>.partial`, switched to a
  standalone rollback-journal file, then verified (`integrity_check`, same `user_version`, same schema) and only then renamed.
  Names are UTC timestamps with `-2`, `-3`… on a collision; nothing is overwritten. A backup younger than 24 h is reused.
- Crates never deletes backups (a retention policy is planned with the settings UI).
- Restore: `DatabaseBackup.restore` (verified first; the current files move to `backups/replaced-<time>-<id>/`), or by hand: [RECOVERY.md](RECOVERY.md).

### Differences from the legacy scanner (deliberate)
| Area | Legacy | Crates |
|---|---|---|
| Junk-named folders (`$RECYCLE.BIN`) | name skipped, contents indexed | not entered |
| Unreadable folder | files below it marked missing | left unchanged, reported |
| Root folder deleted | treated like an unmounted drive | root `missing`; renamed roots found via bookmark |
| Bookmarks | none | stored on add, refreshed when stale |
| Cancelled scan | flushes pending updates | walk cancellation writes nothing |
| Kind for extensions outside the table | `other` | asked of UTType (`m4b` → audio, `webarchive` → document) |
| `files.uti` | empty | the file's UTI where the system knows it |

Kept on purpose because a shared database needs them: byte-exact names, inclusion rules, column meanings (ms timestamps,
0 for pre-1970 mtimes, inode as `fs_file_id`, size 0 for packages), the relink cascade with unique matches only, volume
anchoring. The one row difference with both apps scanning the same root is a `$RECYCLE.BIN` file, which the legacy app keeps `ok`
and Crates marks `missing`; it ends when the legacy app is retired (S4).

### Measurements (Apple silicon, internal SSD, release builds)
`Tools/legacy-check/compare-scans.sh` on generated content (`make_scan_content.py`, 100 000 bulk files + 40 edge cases, 550 MB):

| | Legacy (Rust) | Crates |
|---|---|---|
| First scan, 100 039 files | 1 099 ms | 1 425 ms |
| Rescan, nothing changed | 169–197 ms | 241–281 ms |
| Rows identical (all columns compared) | | 100 039 of 100 039 shared |

Crates stages on the same folder (`ScanBenchmarkTests`): walk 100 ms (1 directory at a time: 266 ms; 16: 89 ms), detection 3 ms
(empty index) / 75 ms (full index), reading the index 84 ms, writing 100 039 new rows with search entries 1.2 s. Writing dominates
and runs the same SQL as the legacy scanner; skipping GRDB's argument validation saved only 3 %, so the difference is in
SQLite itself (Apple's system build vs the bundled build in rusqlite).

## S3 notes (2026-12-14)

### What the window is
- **One window per library.** `WindowGroup(id: "main", for: UUID.self)`: the window's value is the library it shows.
  Switching library (sidebar switcher) changes that value; File ▸ New Window (⌘N) opens another window, which starts on the
  most recently used library that can be opened. A window with no value shows the **library picker** (also Library ▸ Show All
  Libraries, ⇧⌘L). Replaces S2's separate list window, and lets macOS restore each window's library.
- **States, each with its own view:** loading the library list; the list failed (including a Debug build started without
  `-CratesDataDirectory`); no libraries; the picker (missing, corrupted, newer-schema libraries and unreadable registry rows
  explained and not openable); opening a library; a library that failed to open, with the way back to the picker; a library
  with no folders; a folder never scanned; a root whose drive isn't connected or whose folder is gone (banner, remembered
  files still listed, Finder actions disabled); a scan running (banner with progress and Stop); an empty folder; a filter
  with no matches; nothing selected in the sidebar.
- **Layout:** `NavigationSplitView` with an `.inspector`. Minimum 820×480, default 1180×740, `.windowResizability(.contentMinSize)`.
  - *Sidebar:* the library switcher (Crates' mark, name and totals; a menu with every library, New, Rename, Show All); a
    **Library** section (Overview); a **Folders** section with each root and its subfolders as a tree; Add Folders at the
    bottom. Collections and Tags arrive as sections of their own (`SidebarItem` gains a case each); nothing is shown for them
    before they exist.
  - *Content:* the **overview** (totals, a proportional bar of kinds with a legend, a card per folder with its status and
    scan) or the **folder browser** (direct subfolders, then files; Name, Date Modified, Size, Kind; sortable; double-click
    opens a folder in place or a file in its default app; context menu Open and Show in Finder; a path bar with every
    ancestor as a button and the folder's counts).
  - *Inspector:* grouped form for the library, a root, a folder, a file (Finder icon, kind, size, dates, UTI, location) or
    a multiple selection. Later milestones add sections (tags, fields) beside "Information".
- **Toolbar:** back/forward (navigation group), Scan (this folder's root; every root from the overview) or Stop, Add Folders,
  inspector toggle, and in folders a search field that filters the current folder by name. Library-wide search is S6.
- **Menus:** File ▸ New Library…, Add Folders… (⇧⌘O); Edit ▸ Find in Folder (⌘F); Go ▸ Back (⌘[), Forward (⌘]), Enclosing Folder (⌘↑), Open (⌘↓),
  Library Overview (⌘0); Library ▸ Scan Folder (⌘R), Scan All Folders (⇧⌘R), Stop Scanning (⌘.), Rename Library…, Show All
  Libraries; plus the system Sidebar, Toolbar and Inspector commands. Menu items act on the key window through
  `FocusedValues` and are disabled when it can't.

### How it is built
- **Presentation and logic stay apart.** `LibraryStore` and `LibraryModel` hold what the app knows (libraries, roots, scans,
  listings) and call CratesCore; `BrowserModel` holds only what one window shows; views read them and send intents. Nothing in
  the app writes SQL or touches the database directly.
- **Folders come from the index**, not from the disk: `Library.folderContents(of:)` groups the files below a folder by their
  next path component in one SQL query (a byte-range condition on `rel_path`, which SQLite answers from the unique `(root_id, rel_path)` index; `EXPLAIN QUERY PLAN` confirms it), with
  BINARY grouping so NFC and NFD names stay distinct, as on disk). So a folder appears only if it holds indexed files; empty
  folders and excluded ones don't show. Offline drives stay browsable.
- **Listings are cached per index revision.** `LibraryModel` keeps each folder's listing until a scan finishes or a folder is
  added (`revision` increases); the sidebar tree and the browser share the cache. Sidebar subfolders load when a row is
  first expanded; roots load at once to know whether they have subfolders.
- **Navigation history** (`NavigationHistory`) and **folder locations** (`FolderLocation`, byte-exact equality) live in
  CratesCore so they are unit-tested; the app has no test target yet. Going to a place records it; Back and Forward move
  through it; places on a root that was removed are dropped.
- **Identity:** the accent colour and the library mark come from the app icon's blue (light #465FE6, dark #6E8BFF), and the
  mark's stacked-photo glyph echoes the icon. Everything else is system: SF Pro, semantic colours, standard controls, Finder
  file icons (`NSWorkspace`, cached per type), one SF Symbol and hue per file kind.
- **Sandboxing:** nothing added depends on being unsandboxed. Folders arrive through the open panel or drag and drop (and are
  bookmarked, S2); opening files and revealing them in Finder use `NSWorkspace`.

### Measurements
`ScanBenchmarkTests` (release build, 100 039 files): listing the root (7 folders) 59 ms; listing `Bulk` (100 000 files below,
100 folders) 60 ms. Listings run off the main actor and are cached, so a folder is computed once per scan.

### Not in S3 (by design)
Thumbnails, grid view, Quick Look, tags, collections, fields, library-wide search and sorting by more than one key (S4–S7).
The S3 folder table is a SwiftUI `Table` over one folder's direct contents; S4 replaces it with the `NSTableView` list and
`NSCollectionView` grid over result sets, which scale to whole libraries.

## UI direction: current Apple Human Interface Guidelines
- **Native window chrome**: the system draws it (unified toolbar, sidebar material, current macOS glass controls), so it follows
  each macOS release without imitation.
- **Three-pane layout** like Finder/Photos: source-list sidebar · content · inspector (toggle ⌃⌘I, the system shortcut).
- **System typography and colour**: SF Pro (system font), semantic label/fill/separator colours, follows the
  system accent colour and Light/Dark appearance automatically. Tag colours use Apple's system palette
  (red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray).
- **Motion and density**: 13 px body text, 28 px sidebar rows, 8–12 px continuous corner radii, subtle spring transitions,
  honours Reduce Motion / Reduce Transparency.
- **Keyboard-first**: ⌘F search, Space QuickLook, ⌘1/⌘2 grid/list, ⌘+/⌘− zoom, ⌘K command palette.
