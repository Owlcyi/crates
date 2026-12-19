# Crates: Architecture

Status: v0.8 (2026-12-18) · **Native macOS app for tag-based file discovery** · S0–S5 complete, S6 implemented (in review) · [tag-first product direction and roadmap](#product-direction-tag-first-discovery-approved-2026-12-14) approved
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
Everything not marked as implemented is planned. The product is **tag-first** (see
[Product direction](#product-direction-tag-first-discovery-approved-2026-12-14)); where an older passage below puts folders
or milestone numbers differently, that section and its roadmap take precedence.

### 2.1 Guiding principles
1. **Originals are sacred.** The core opens user files read-only. Only the planned `FileOps` module (S9) will be able to
   change the file system: every change an explicit, user-confirmed operation (rename, move, trash), logged and undoable.
   Deletion always goes to the Trash.
2. **Local-first, single file of truth.** One SQLite DB per library, WAL mode. No network.
3. **CratesCore owns the data; the app owns pixels.** Indexing, querying, thumbnailing and file operations live in the
   `CratesCore` package, which has no UI dependencies and is tested on its own. Views ask for ID lists and small models.
4. **One query engine.** Search bar, filter UI and smart collections all compile to the same `Query` AST, which compiles to SQL.
5. **One schema, two apps (until a v3 migration).** The Swift app and the legacy Tauri app read and write the same
   `library.db` format; Crates always opens legacy databases.
6. **Tags first, folders second.** Files are found through tags, independently of where they are stored. A file can have any
   number of tags; tags form a hierarchy; folders are sources of files and a secondary way to browse.
7. **Visual discovery.** Results are shown as thumbnails first; the physical location is always available, never required.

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
└─ legacy/tauri/                  Tauri reference app, frozen after S4 and kept for reference
```
Added in S4: `CratesCore/Results/` (result sources compiled to SQL, result sets, paged rows), `CratesCore/Thumbnails/`
(`ThumbnailService`, disk cache) and `App/Results/` (the reusable grid, list, Quick Look and status bar).
Planned additions, created with their milestone (empty placeholder folders are not committed):
`CratesCore/Query/` (S6: AST, parser, SQL compiler), `CratesCore/Tags/` (S5: `TagGraph`, closure maintenance),
`CratesCore/FileOps/` (S9: confirmed operations, op log),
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

- **Thumbnails (S4):** `ThumbnailService` is a `Sendable` final class (locks, no actor hop per cell): an `NSCache` lookup is
  synchronous for scrolling, generation runs on Quick Look's queues behind an `AsyncLimiter` (6 in flight, newest first,
  cancellable), and disk reads and writes run off the main actor.

Planned (S5–S11): `VolumeMonitor`, `FSEventWatcher` and `TagGraph` actors, and live UI updates through GRDB `ValueObservation`.

Platform: macOS 15 or later. Developer ID distribution, not sandboxed. Every root stores a bookmark (S2); a sandboxed build
would make it security-scoped.
Development needs Xcode; the Command Line Tools lack the SwiftUI macro plugins (S0).

### 2.3 Where data lives
```
~/Library/Application Support/dev.filelibrary.desktop/
  app.db                         # list of libraries, prefs
  libraries/<library-uuid>/
    library.db                   # all metadata (+ FTS5 tables)
    thumbs/ab/cd/<key>.jpg|png   # thumbnail cache of the legacy app (Crates does not use it; see §2.8)
    backups/library-YYYYMMDD-HHMMSSZ.db   # verified copies, made before Crates writes (see S2 notes)
  backups/app-YYYYMMDD-HHMMSSZ.db         # the same for app.db
```
The data folder stays `dev.filelibrary.desktop/` so the Swift app finds libraries created by the Tauri app; the bundle identifier
is `dev.filelibrary.crates` (S2; development builds use `dev.filelibrary.crates.dev`), and the folder is named explicitly in
code rather than derived from it. Only a Distribution build opens it by default (see
[Release-launch safety](#release-launch-safety-2026-12-17)); development builds need `-CratesDataDirectory`. A library has
**N roots** (folders, possibly on different volumes). Optional later: "portable library" mode that stores `library.db` on the drive itself.

Crates' own thumbnail cache (S4) is a cache, not library data, so it lives in the user's Caches folder:
`~/Library/Caches/dev.filelibrary.crates/Thumbnails/<library-uuid>/ab/cd/<key>.thumb` (development builds with
`-CratesDataDirectory` use `<data folder>/Caches/Thumbnails/<library-uuid>/`; a development build without it opens nothing).
Deleting it loses nothing but time.

### 2.4 Schema
The schema is the append-only migration files in `CratesCore/Storage/Migrations/` (`app-NNNN.sql`, `library-NNNN.sql`;
`user_version` = number applied). They are byte-for-byte the legacy app's migrations, and a parity test keeps them identical
until a v3 migration is needed (D2–D3); after that they evolve with Crates. S0 and S1 verified that Crates opens legacy databases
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
*S6 implements a structured search (tags with All / Any / Exclude, kind, location, date) rather than the full AST and text
syntax below; see the [S6 notes](#s6-notes-2026-12-18). The measured compilation strategy, default semantics and revised
targets are in [Search architecture](#search-architecture); they refine this section. Saved searches are S7.*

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
*S4 implements generation, both caches, Quick Look (panel) and the inspector preview; richer previews are S8. Where S4 differs
from the plan below it says so in **bold**; see the [S4 notes](#s4-notes-2026-12-14).*

**As built (S4, approved deviation):** the cache is **independent of the database**: no rows in the legacy `thumbs` table and
no files in the library's `thumbs/` folder. A memory `NSCache` (256 MB cost limit) sits over a disk cache of files named by
the key below, evicted least recently used by file modification date (touched on every read) under a **2 GB budget per
library**, checked when the library opens and every 2 000 writes. Requests ask for the `.thumbnail` representation only (the
cell shows the Finder icon until it arrives). Size classes are 256, 512 and 1 024 px, chosen from the cell's pixel size;
making the cells bigger asks visible cells for the larger class (the current picture stays until the sharper one
arrives), making them smaller asks for nothing. Only one negative answer is remembered: Quick Look has no thumbnail for
the file's type, stored as an empty `.unavailable` marker keyed without the size class (no thumbnail at one size means
none at any), and retried when the file changes or the generator version does. A failure that may pass is never
remembered and is retried on the next request: Crates can't open the file (no permission, privacy protection, gone; a
read-only `open` and `close`, nothing read), or Quick Look fails in any other way, including generation failures caused by
a file or permission error. Reasons: the cache never writes to `library.db` (no backups, migrations or writer contention for a cache),
the legacy app keeps reading its own table unchanged, and the whole cache can be deleted safely.

**Generation:** `QLThumbnailGenerator` covers images (including HEIC/RAW), PDF, video, Office/iWork, fonts, 3D and any type with an
installed Quick Look extension. Requests ask for all representation types, so a cell shows the type icon at once (0.1–0.3 ms in S0)
and the real thumbnail when ready (9–11 ms p50). Four to six requests run in flight (throughput stops improving at 8). Requests for cells that
scroll away are cancelled. Fallback: the Finder icon.

**Size classes:** grid = 2× the cell size in pixels (about 288×240 px, about 270 KB decoded); large = 1280 px for the inspector.
(S0: 512 px grid thumbnails decode to about 1 MB each.)

**Cache (original plan):** memory `NSCache` of decoded `CGImage`s (budget about 256 MB), then disk `thumbs/ab/cd/<key>.jpg|png`, where
`key = SHA-256(file_id, size, mtime, size_class, generator_version)`. Disk hits are decoded off the main thread
(`kCGImageSourceShouldCacheImmediately`; 0.5 ms p50). The `thumbs` table tracks bytes and last use for per-file LRU eviction under
a user budget (default 2 GB). Failures are recorded with the generator version, so an upgrade retries them.

**Previews:** `QLPreviewView` in the inspector and `QLPreviewPanel` on Space (any type), `PDFView` (PDFKit), `AVPlayerView` (AVKit),
and plain text or Markdown rendered natively.

### 2.9 User interface
*Today (S4): one window per library with a sidebar (library switcher; Library: All Files, Untagged, Recently Added, Missing
& Offline; Locations: the folder tree), the reusable results component (grid and list, thumbnails, Quick Look, drag out)
for every place, a library overview, an inspector with a preview, a library picker, and menus; see the S3 and
[S4 notes](#s4-notes-2026-12-14). Justified rows, the tag tree and tag entry are still to come (S5). The tag-first sidebar
and the tagging workflow are described in [Experience](#experience).*

- **Window:** `NavigationSplitView` (sidebar, content, `.inspector`), unified toolbar, `.searchable` with tokens, commands and menus.
- **Grid:** `NSCollectionView` in `NSViewRepresentable` with a custom O(1) layout (uniform grid; justified rows from stored aspect ratios).
  Cells are AppKit with layer-backed images, never `NSHostingView` per cell. S0: 0 dropped frames at 100k and 1M items, p95
  main-thread work 1–2 ms per frame, against 6–9 ms for SwiftUI `LazyVGrid`.
- **List:** view-based `NSTableView` with sortable columns over the same result set.
- **Sidebar tag tree:** `NSOutlineView` (drag a tag onto another to move it there: one parent per tag, D5). Tag entry: `NSTokenField`.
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
- Opening only reads (since 2026-12-17): `app.db` and `library.db` are opened through read-only connections, and backed up,
  opened for writing and (a library) recorded as opened at their first change; a schema migration is such a change.
- Only a Distribution build defaults to the real data folder; development builds (Debug, Release) need
  `-CratesDataDirectory` and have their own bundle identifier. See [Release-launch safety](#release-launch-safety-2026-12-17).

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
*S0–S3 are done. From S4 on, the approved tag-first [revised roadmap](#revised-roadmap-d10) (S4–S12) applies; the original
S4–S11 plan (folder-first, M2–M9 parity) is superseded and stays in git history.*

| # | Milestone | Scope | Done when |
|---|---|---|---|
| **S0** ✅ | Feasibility spikes | Grid, thumbnails, GRDB compatibility, scanning, memory | All gates passed (see S0-FEASIBILITY.md) |
| **S1** ✅ | Core foundation | `CratesCore` package, GRDB pool, `.sql` migrations + parity test, `LibraryRegistry`, models, ported tests (CI not set up yet) | Swift opens, creates and lists libraries that the Tauri app can also open |
| **S2** ✅ | Volumes, scanner, relink, backups | Volume identity, bookmarks, getattrlistbulk walker, byte-exact paths, change detection, relink planner, verified backups, benchmarks | Parity: identical rows to Rust on generated fixtures; benchmarks recorded (see S2 notes) |
| **S3** ✅ | App shell and navigation | NavigationSplitView, sidebar with library switcher and folder tree, overview, folder browser, inspector, library picker, menus, back/forward | One window to create a library, add folders, watch them scan and browse what was indexed (see S3 notes) |
| **S4** | Visual results | See the [revised roadmap](#revised-roadmap-d10) | Implemented; awaiting review (see S4 notes) |

### 3.3 Rules while both apps exist
- Each milestone starts only after the previous one has been reviewed.
- The schema is the contract: migrations stay append-only and identical in both apps until a v3 migration is needed (see D2–D3).
- Parity is checked by tests: fixture folders are scanned by both implementations and the rows compared
  (`Tools/legacy-check/compare-scans.sh`).
- Behaviour of the legacy app that Crates keeps is covered by Swift tests; deliberate differences are documented (see the S2 notes).
- `library.db` and `app.db` are backed up before the Swift app first writes to them (implemented in S2). The thumbnail cache
  will be regenerated (new generator version).
- After S4 the Tauri app is frozen: no further changes, but it is preserved in `legacy/tauri/` on `main` as a reference.
  Its database format stays readable by it until a v3 migration is needed (D3).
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
4. **Debug builds never use the default data location**: they need `-CratesDataDirectory`. (Since 2026-12-17 this holds
   for every development build, Release included; only Distribution builds use the default location.)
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
and Crates marks `missing`; it stops mattering once the legacy app is frozen (S4) and no longer used to scan.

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

## S4 notes (2026-12-14)
*Implemented and in review. It follows the [results component](#results-component-s4-requirement) design; the type the
design calls `ResultsController` is `ResultsModel`.*

### What the window shows
- **Sidebar:** the library switcher (its menu also opens Library Overview); **Library**: All Files (with its count), Untagged,
  Recently Added (added in the last 30 days, counted from the start of today), Missing & Offline (with a count when any
  file is missing or offline); **Locations**: the roots and their subfolder trees. A new window opens All Files.
- **Every place shows the same results view**, as a grid or a list (⌘1 / ⌘2, toolbar picker; the choice and the thumbnail
  size are remembered). Each place has its own empty state: "No Folders Yet", "No Files Yet", "No Untagged Files",
  "Nothing Added Recently", "Every File Is Available", "Not Scanned Yet", "No Files Here", and "No Results for …" for
  the filter.
- **Grid:** thumbnails with the Finder icon until they arrive, the name under each one (an accent capsule when selected), and a
  badge on offline and missing files (their cached thumbnail is still shown). Thumbnail size: View ▸ Bigger / Smaller (⌘+ /
  ⌘−), the slider in the status bar, or pinch.
- **List:** Name (with a small thumbnail), Date Modified, Size, Kind and Date Added; clicking a header sorts in SQL;
  column widths and order are remembered.
- **Folders:** a strip of the folder's subfolders above the results (click to go in), the folder's files in the results, and a
  path bar in the status bar (each ancestor is a button).
- **Sort** (toolbar menu and View ▸ Sort By): name, kind, size, date modified, date added, ascending or descending,
  remembered per kind of place (folders, All Files, Recently Added and so on). **Filter by Name** (⌘F) narrows any place;
  typed in the overview, it filters All Files. There is one search field for the whole window (see the bugs below).
- **Actions, the same in grid and list:** Return or ⌘↓ or double-click opens (asking first above 10 files); Space or ⌘Y toggles
  Quick Look, which follows the selection; arrow keys move the selection; ⌘A selects all; the context menu has Open, Quick Look,
  Show in Finder and the place's own items (Show in Enclosing Folder from library places); dragging out offers **copy only**,
  so a drag can never move or delete an original.
- **Status bar:** the count, "N of M selected", and the folder path bar where there is one.
- **Inspector:** a medium thumbnail above the file's details, Open and Show in Enclosing Folder; for several files, their
  count and total size (computed in SQL).

### How it is built
- **Sources to ids (CratesCore).** `ResultQuery(source:sort:nameFilter:)` → `ResultQueryCompiler` → one parameterised SQL
  query returning the ordered file ids → `ResultSet`. Sources: `.allFiles`, `.untagged`, `.recentlyAdded(since:)`,
  `.unavailable`, `.folder(FolderLocation)`, `.files([Int64])`; S5–S7 add tag, query and collection sources without changes
  to the views. Ignored files never appear. A folder is a byte range on `rel_path` plus "no further `/`", answered from the
  `(root_id, rel_path)` index.
- **Index-only fast path.** All Files without a filter, and Recently Added sorted by date added, are read by scanning a
  covering index (`files_by_name`, `files_by_mtime`, `files_by_added`, `files_by_size`) and leaving out the ignored files. A
  test checks that it returns exactly what the general query returns for every source and sort.
- **Name sorting is case-insensitive** (`COLLATE NOCASE`, then id), not Finder's numeric order (**approved deviation**):
  `localizedStandardCompare` over 250 000 names takes 841 ms against 13 ms. Finder-style sorting can be reconsidered later
  (an ICU collation or a stored sort key).
- **Name filter:** three or more characters use the existing trigram `fts_names` index, shorter text uses `LIKE`. Both the
  NFC and the NFD form of the text are matched (by bytes, so canonically equal strings are not merged), so a name typed on a
  keyboard finds names written by older file systems.
- **Rows are loaded in pages** of 200 by id (`json_each`), up to 120 pages kept (24 000 rows), least recently used dropped. The
  views ask for rows as they scroll and prefetch ahead; a reload changes a generation number, so late pages from an old
  result set are ignored. Selection is a set of file ids, so it survives re-sorting, switching between grid and list, and a
  rescan; the rows of a selection (up to 20 000) are fetched for Quick Look, dragging and the inspector.
- **Views (App/Results):** `ResultsGridView` is an `NSCollectionView` with `ResultsGridLayout`, a uniform grid that computes
  any item's frame in O(1); cells are layer-backed AppKit views. `ResultsListView` is a view-based `NSTableView`. Both use
  `ResultsInteraction` (drag, menu) and `ResultsQuickLook` (the `QLPreviewPanel` data source), and know nothing about
  folders, tags or navigation: the place supplies its empty state, its menu items and what Open does through
  `ResultsActions`. `BrowserModel` maps sidebar places to sources and sort orders.
- **Thumbnails:** see §2.8 (approved deviation: a cache of its own, not the `thumbs` table). Keys are
  SHA-256 of file id, size, modification time, size class and generator version, so an edited file gets a new thumbnail;
  offline files show what was cached. Only "this type has no thumbnail" is cached as a failure (see §2.8); Quick Look's
  errors were measured on scratch files to tell it apart from a permission error, which looks the same at the top level
  (`QLThumbnailError.generationFailed`) but carries `EACCES` underneath.
- **Original files are never written:** thumbnails are read through Quick Look, opening goes through `NSWorkspace`, and
  drags offer copy only. Tests check that a file's bytes and modification date are unchanged after generating its thumbnail.

### Measurements
Query timings come from the opt-in `ResultBenchmarkTests` (release build, Apple silicon, 250 000 generated files in about
1 000 folders; 200 tags and 308 333 assignments; 16 667 files untagged):

| Result set | Median |
|---|---|
| All Files by name / date modified / date added / size (index scan) | 13 / 12 / 12 / 12 ms |
| All Files by kind (general plan) | 97 ms |
| Untagged (16 667 files), any sort | 34–38 ms |
| Recently Added (all 250 000 here) by date added / modified / size / name | 14 / 65 / 49 / 136 ms |
| Folder of 12 000 files / of 300 files | 5 ms / 0.1 ms |
| Fixed list of 10 000 ids | 9–11 ms |
| Filter "IMG_0" (2 500 matches) / "summit-0" / "e" (151 974 matches, `LIKE`) | 0.7 / 5 / 47 ms |
| Page of 200 rows by id | about 0.4 ms (100: 0.2 ms, 1 000: 2.0 ms) |
| Total size of 250 000 ids (inspector) | 75 ms |

Scrolling comes from the app's benchmark (`-CratesBenchmark <output.json>`, `App/Support/ResultsBenchmark.swift`): a
display link scrolls All Files (250 000 results) in the grid at 2 000 pt/s for 8 s and 20 000 pt/s for 5 s, switches to
the list, scrolls it the same way (6 s and 4 s), then jumps to 25/50/75/100/0 % of the list. Release build, the default
1 180 × 740 window with the inspector open (3 grid columns at the default 150 pt, 14.3 M pt of content; list 6.0 M pt),
60 Hz display, nobody using the Mac (each run started after 2 minutes without input, which was checked again at the end).
"Cold" starts with an empty thumbnail cache; "warm" reuses the disk cache of the run before; the memory cache always
starts empty. "Work" is the main-thread time of one scroll step including layout and cell configuration; a hitch is a
frame over 25 ms.

| Phase | Frame p50 / p95 / max (ms) | Work p50 / p95 / max (ms) | Hitches | CPU |
|---|---|---|---|---|
| Grid 2 000 pt/s, cold | 16.7 / 16.7 / 16.8 | 0.3 / 1.1 / 2.2 | 0 | 28 % |
| Grid 20 000 pt/s, cold | 16.7 / 16.7 / 16.8 | 1.4 / 1.5 / 1.7 | 0 | 135 % |
| Grid 2 000 pt/s, warm (two runs) | 16.7 / 16.7 / 49–56 | 0.5 / 2.0–2.2 / 5.9–7.2 | 1–2 | 31–32 % |
| Grid 20 000 pt/s, warm (two runs) | 16.7 / 16.7 / 16.8 | 1.2–1.4 / 1.4–1.6 / 2.7 | 0 | 83–114 % |
| List 2 000 pt/s (three runs) | 16.7 / 16.7 / 99–123 | 1.3 / 2.2 / 8.5–9.3 | 1–2 | 40–42 % |
| List 20 000 pt/s (three runs) | 16.7 / 16.7 / 16.8 | 4.9 / 5.5–5.7 / 6.5–10.4 | 0 | 68–71 % |

- **Thumbnails:** each run makes 2 037 requests (every cell shown). Cold: 1 590 generated, 447 cancelled (scrolled away
  before their turn), 0 failed. Warm after the cold run: 1 590 disk hits (78 %) and the 447 generated then; the run after
  that: 2 037 disk hits (100 %). A further 361–365 lookups per run were memory hits. 2 037 cached thumbnails take 220 MB on
  disk (about 108 KB each: a 150 pt cell on a Retina display uses the 512 px size class). At that size the 2 GB budget
  holds about 19 000 thumbnails, so on a 250 000-file library browsed end to end the least recently used are evicted and
  regenerated when shown again.
- **Memory** (physical footprint): 108–118 MB when the benchmark starts; peak 651 MB cold, 434 MB and 374 MB warm. The
  decoded-thumbnail cache is limited to 256 MB; the rest of the cold peak is Quick Look's generation.
- **Jumps** in the list (25–100 % and back to the top) show the new position on the first or second frame (17–33 ms).
- The list's 1–2 hitches per steady run are long frames (99–123 ms) that the benchmark doesn't attribute; the fling phase
  that follows has none.
- **Not measured:** 120 Hz displays, a full-screen window, other grid sizes, the list's thumbnails (it shows cached ones
  only), and libraries on external or network drives.

**Bugs found during verification, all fixed:**
- The grid stopped adding cells after the first screen: the collection view removed its own key-window observers with
  `removeObserver(self)`, which also removed NSCollectionView's observation of its clip view. The scrolling numbers above
  were measured after the fix; the S0 spike measured frame times without counting the cells created, which this
  benchmark now does.
- The list crashed in a fast scroll when a page loaded entirely outside the visible rows.
- A Release launch could show "Can't Read Library": the window's loading task was cancelled while the library opened and
  the cancellation was kept as a failure. Loading now runs in its own task.
- Opening a folder from All Files crashed: each place had its own `.searchable`, and SwiftUI added the new toolbar search
  item before removing the old one, which NSToolbar refuses. There is now one search field on the window.
- ⌘Y showed "No items selected" when the results view didn't have focus (after switching grid and list); the view now
  takes focus before the panel opens.
- The subfolder strip took half the window's height (a horizontal scroll view is greedy); it now takes only its own.

**Fixed after the final review (2026-12-17):**
- **Thumbnail failures that may pass were remembered for good.** Every Quick Look failure wrote a `.none` marker, so a
  permission denial (or any passing error) hid the file's thumbnail until the file changed. On the 2026-12-14 incident
  library, 98 of the 1 572 markers were for `.js` and `.json` files, which do have thumbnails when readable. Now only
  "no thumbnail for this type" is remembered (`.unavailable`, any size); everything else is retried. `.none` markers from
  earlier builds are ignored, not deleted (they are empty and age out with the cache). Tests: a type without a thumbnail
  is asked once and remembered at every size and across launches; a file without read permission leaves nothing behind
  and gets its thumbnail once readable; a passing failure is retried until it succeeds; Quick Look's measured errors are
  read correctly; old markers are ignored; the large size class gives a sharper picture than the medium one.
- **Thumbnails stayed blurry after zooming in.** Visible grid cells kept their 512 px picture when the cells grew past
  the 1 024 px threshold; they now ask for the larger size (a request still on its way for the smaller size is
  cancelled), keep showing the current picture until the new one arrives, and never ask again when the cells shrink.
- **The Sort menus could show a stale order** after sorting by a list column header: they read the remembered order of
  the place, which SwiftUI didn't observe. They now read the order of the results' current query.

### Release-launch safety (2026-12-17)
**The problem.** Until 2026-12-17 any launch of a Release build without `-CratesDataDirectory` opened the real data folder
(`~/Library/Application Support/dev.filelibrary.desktop/`): a double-click on a locally built app, Xcode's Run with a
Release scheme, window restoration at login, and the crash dialog's **Reopen**, which relaunches without the original
arguments. And opening wrote: backups of both databases, GRDB's WAL setup and the library's last-opened time, before the
user did anything. That is how the 2026-12-14 incident happened: a Release test instance started on scratch data crashed (a
bug fixed since), was relaunched by "Reopen" (launched by launchd, no arguments), opened the real libraries and crashed
again 14 seconds later. Analysis of copies found no damage: in `app.db`, GRDB's create-and-drop of a scratch table and the
library's last-opened time; in `library.db`, only that create-and-drop (its contents dump byte for byte the same as the
backup's); integrity checks passed; Crates' own backups of both databases and an empty-marker thumbnail cache were created.

**The safeguard (implemented):**
1. **Only a Distribution build may default to the real folder.** A third build configuration, **Distribution** (a copy
   of Release, used by Product ▸ Archive), sets the Swift condition `CRATES_DISTRIBUTION`. Debug and Release are
   development builds: without `-CratesDataDirectory` they open nothing and show "Development builds only use a data
   folder passed with -CratesDataDirectory". The rule is `DataLocations` in CratesCore (tested in `DataLocationsTests`);
   caches follow it (inside the given data folder, or the app's Caches folder for Distribution only).
   `-CratesOpenLibrary` works in both development configurations.
2. **Development builds have their own identity:** bundle identifier `dev.filelibrary.crates.dev`, display name
   "Crates Dev". Their saved windows, crash relaunches, preferences and caches stay apart from the shipping app's
   (`dev.filelibrary.crates`, "Crates").
3. **Opening only reads.** `app.db` and every `library.db` are opened through read-only SQLite connections
   (`DeferredWriteDatabase`), which can't change the file, not even by a checkpoint when they close. The first write opens
   the writer: backup first, then the connection that can write (GRDB's WAL setup), the migrations, and for a library
   the last-opened time. A schema older than this version supports is migrated (so backed up and recorded) at once,
   since a migration is a change. If the backup fails, that first change fails before writing and the next one tries
   again. SQLite opens a WAL database read-only only when its `-wal` file exists, so a missing one is created empty
   (exclusively, never replacing one another connection made); an empty WAL holds no changes. "Last opened" now means
   "last changed by Crates", so merely viewing a library no longer moves it to the top of the picker.

**Tests:** `DataLocationsTests`; `openingATauriLibraryChangesNothing` (both databases byte for byte, no backup, no time);
`theFirstChangeToATauriLibraryBacksUpWhatRustWrote`; `reopeningTheRegistryWritesNothingUntilItsFirstChange`;
`aFailedBackupStopsTheFirstChangeBeforeAnyWrite`; `openingAndReadingWriteNothingEvenWithChangesInTheWAL` (the incident
replayed: committed changes still in both `-wal` files; opening, reading and listing leave every byte of the four files
as it was and see the changes); `theFirstChangeRecordsTheTimeAndUnknownIdsAreNotFound`; and the existing backup-before-
migration tests, unchanged.

**Launch verification** (clean builds of all three configurations, started after 2 minutes without input, each under a
scratch home through `CFFIXED_USER_HOME`, so even a mistake could only reach scratch files):
- Debug and Release, started with **no arguments** (as "Reopen" starts them): both showed the refusal, and nothing at all
  was created in the scratch home.
- Release with `-CratesDataDirectory '~/honor-check'` created its registry inside the scratch home, which showed that
  the signed app honours the scratch home, so the Distribution check below was safe.
- Distribution, with a copy of the Tauri fixture as its "real" folder inside the scratch home: it opened that folder
  and every database file stayed byte for byte the same; the only new files were empty `-wal` files and the `-shm`
  indexes, and no backup was made. macOS restored a window from the shipping identifier's saved state left by earlier
  test builds (window state ignores `CFFIXED_USER_HOME`), which is exactly what the separate development identifier
  now prevents; the window showed "Library not found".
- The real data folder's files, sizes, modification times and backups were the same before and after.

### Not in S4 (by design or deferred)
- Tags, tag sources and tag assignment (S5); library-wide search with tokens (S6); collections (S7).
- Justified rows (the grid is uniform), richer previews in the inspector (PDFKit, AVKit, text; S8).
- Subfolders are shown in a strip above the results, not as items in the grid or list.
- Quick Look and dragging of a selection larger than 20 000 files include only the rows already loaded.
- Recently Added sorted by anything but date added, and any sort by kind, use the general plan (50–140 ms at 250 000).
- The app still has no test target; the results views were verified by hand (scripted input on scratch libraries, see
  below) and with the benchmark harness.
- `ResultsCollectionView` overrides `mouseDown:` (double-click to open), so AppKit turns off NSCollectionView's gesture
  recognizers and uses its older event handling; selection and dragging were verified to work this way.

### Interactive verification
Done on scratch libraries with the Release and Debug builds, by synthetic keyboard and mouse input that only acted while
Crates was frontmost and the pointer hadn't moved since the last step:
grid ↔ list keeps a two-file selection (⌘1/⌘2); arrows and ⇧-arrows move and extend the selection; Return, ⌘↓ and
double-click open the file in its default app; selecting 14 files and pressing Return asks first ("Open 14 files?") and
Cancel opens nothing; Space and ⌘Y open and close Quick Look in the grid and in the list, and arrow keys move its preview;
the subfolder strip and the path bar navigate; the sidebar tree reveals the current folder; Untagged, Recently Added,
Missing & Offline, "No Folders Yet", "No Files Here" and "No Results" show their empty states; deleted files appear in
Missing & Offline with their cached thumbnails and a badge after a rescan; dragging a photo onto a Finder window on the
same volume (where Finder's default is to move) copied it, and every original's SHA-256, size and modification date were
unchanged afterwards. The 2 GB disk budget is tested at full size (`theDefaultBudgetKeepsTheCacheUnderTwoGigabytes`:
2.25 GB of entries trimmed to exactly 2 GB, oldest first). To reach the Untagged and Recently Added empty states before S5 can tag files,
the scratch library's files were tagged and their added dates moved back 60 days directly in its database.

## S5 notes (2026-12-17)
Tag management, hierarchy and assignment, on the v2 schema with no migration. The legacy app is untouched and still reads
everything S5 writes (it uses `file_tags` and `tag_closure`, which S5 keeps exact).

### Components
| Where | What |
|---|---|
| `CratesCore/Tags/TagName.swift` | Name normalisation and validation, the identity key and the search key |
| `CratesCore/Tags/TagGraph.swift` | `Tag`, `TagColor`, and `TagGraph`: an in-memory snapshot of tags, aliases and parent links (3 queries; 26 ms for 5 000 tags) for the sidebar tree, autocomplete, pickers and live name checks |
| `CratesCore/Tags/Library+Tags.swift` | The single write path (create, rename, colour, aliases, move and reorder, delete, merge, assign, remove, restore) and the tag reads (graph, counts, per-selection counts, deletion impact, file ids for dropped URLs) |
| `CratesCore/Tags/TagChange.swift` | `TagError`, `TagChange` and `TagRestorePoint`, the exact Undo and Redo states |
| `ResultSource.tag(id)` | A tag's files and its descendants' files (D6), through `file_tags_by_tag` and `tag_closure` |
| `App/Models/TagsModel.swift` | One per open library: the graph, the sidebar counts, a serial queue of changes, and undo registration |
| `App/Views/Sidebar/SidebarTagsSection.swift` | The Tags section: tree, counts, context menus, drag and drop |
| `App/Views/Tags/` | The tag editor, Manage Tags, Move To, the assignment editor (inspector and Tags… ⌘T), and shared tag views |

Views hold no rules. Every check (names, cycles, namespaces) runs in CratesCore inside the write transaction. The editors'
live feedback calls `TagGraph.problem(withName:for:namespace:)`, which a test keeps in step with the store's errors.

### Naming rules as implemented (D4)
- **Stored form:** NFC. Spaces, tabs and line breaks at either end are trimmed (a pasted name often ends with a newline).
  Runs of space separators inside the name become one space (U+0020, no-break space and ideographic space included). The
  name must not be empty and may hold at most 120 Unicode scalars, counted after NFC.
- **Refused characters:** controls (tabs and line breaks inside a name included), line and paragraph separators, format
  characters (zero-width space, BOM, bidi controls, soft hyphen, word joiner…), and noncharacters. Allowed: ZWJ and ZWNJ
  (emoji sequences, Persian and Indic text) and the emoji tag characters (subdivision flags).
- **Key:** `folding([.caseInsensitive, .widthInsensitive])` with the fixed locale `en_US_POSIX`, then NFC. That gives full
  case folding (ß = ss), width folding (ＡＢＣ = ABC, ｶﾒﾗ = カメラ) and the same result on every system locale (İ and ı
  stay distinct from i, even on a Turkish Mac). Accents are kept.
- **Deviation, case 6:** Unicode full case folding maps the ligatures U+FB00–FB06 and U+FB13–FB17 to their letters
  ("ﬁ" → "fi"). The approved case says "ﬁle" ≠ "file", so ligatures are copied into the key unfolded; the text around them
  still folds. Other folding special cases (ŉ, ǰ, ΐ) follow Unicode.
- **Namespaces:** names and aliases are unique per `disambig_parent_id`; the tags with none share one namespace.
  - A name equal to another tag's name is `duplicateName`; one equal to another tag's alias is `nameIsAlias`. Both offer
    Merge.
  - An alias equal to another tag's name or alias is refused. An alias equal to the tag's own name, or repeated, is
    dropped.
  - Renaming a tag to one of its own aliases drops that alias.
- **Existing duplicates** (D4 case 18): they load and show as they are. The first one by id is reported in errors.
- **Autocomplete** also ignores accents (`searchKey`, folded once per graph load). Tags whose name starts with the text come
  first.
- All 18 approved cases are tests: `TagNameTests` for cases 1–11 and `TagNamingInLibraryTests` for 12–18, plus extra cases
  (half-width voiced marks, NFD length, tabs, soft hyphen, noncharacters, ZWNJ, subdivision flags).

### Hierarchy (D5)
- New tags get at most one parent.
- **Moving** replaces one parent link: the one the tag is shown under (its primary parent), or the one given.
  - A tag stored with several parents keeps its other links when moved into another tag.
  - **Move to Top Level** removes all of them, since that is its explicit meaning.
  - Nothing else is rewritten.
- **Cycles** are refused before anything is written: a tag cannot move into itself or any of its descendants, and a merge
  cannot move a tag into its own subtree. Descendants are found from `tag_edges` (the stored truth), not from
  `tag_closure`.
- **Closure maintenance:** after a move, delete or merge, only the affected subtree's closure rows are recomputed, from
  `tag_edges`: every ancestor at its shortest depth, plus the tag's own row at depth 0.
  - Closure rows of other tags are never touched, even when they were written inconsistently by another tool.
  - `TagFixture.closureIsExact()` checks the closure against the links after every kind of change.
  - `ResultSource.tag` doesn't rely on the self rows (legacy data may lack them).
- **Multi-parent data** is read as stored. The sidebar shows such a tag once, under its primary parent (its first parent
  in sibling order), and its help tag says "Also under …". Its files appear under every parent.
- **Order:** siblings sort by `sort_order` (numbered first), then by name as the Finder sorts. Move Up and Move Down
  (context menu) renumber that one sibling group 1, 2, 3…. Tags never reordered keep a NULL `sort_order` and sort by name.

### Assignment
- `assignTags(_:to:)` and `removeTags(_:from:)` take any number of tags and files: one statement each over `json_each`, in
  one transaction.
- Ids of files no longer in the library are skipped. A file that already has the tag keeps its original `added_at`.
- The inspector reads a selection's tags with one grouped query over the `(file_id, tag_id)` key: 0.05 ms for one file,
  1.5 ms for 1 000, 105 ms for 100 000.
- Tagging never changes the selection or the place shown. Results that depend on tags (Untagged, a tag) reload in place
  and keep the selection.
- Ways to tag:
  - the inspector's Tags section (one or several files);
  - Tags… (⌘T) and the results context menu;
  - dropping files on a sidebar tag. Drops from the results or the Finder are mapped to file ids through the roots'
    current paths; folders are ignored.
- On a tag's page, the context menu also offers "Remove Tag “X”".
- Implied parents (D8) show dimmed in the inspector and are never stored.

### Deletion (D7) and undo
- **Confirmation:** for example, "Delete “Nature”? Its 2 subtags, Forests and Mountains, will move into “Places” and
  keep their files. 3 files will lose the tag “Nature”; 2 of them will have no tags left. You can undo this." Cancel is the
  default button. The counts come from `tagDeletionImpact`.
- **One transaction:**
  1. Tags disambiguated by the deleted tag are re-pointed to its parent (or to none). If that would collide, the delete
     is refused.
  2. Its children are linked to its primary parent; children with other parents keep them.
  3. The tag row is deleted, and the schema's cascades remove exactly its aliases, links, closure rows and assignments.
  4. The children's closure is rebuilt.
  Files are never given another tag. A test fails the transaction just before commit and finds every tag table
  unchanged.
- **Exact undo for every change** (not only deletion). Each change captures, in the same transaction, the rows it may
  touch, before and after: `TagRestorePoint`.
  - **What is captured:** complete tag rows (every column with its SQLite type), their aliases, the links and closure rows
    of the affected subtree, and the affected `file_tags` rows with `added_at`.
  - **Undo and Redo** restore the before and after states in one transaction.
    - Tag rows are put back with an upsert, never `INSERT OR REPLACE`, whose implicit delete would cascade.
    - Foreign keys are checked at commit (`defer_foreign_keys`).
  - **Ids:** restoring puts back the original id. SQLite reuses the highest rowid after a delete, so a tag created after a
    deletion can take the deleted tag's id. The undo stack undoes that creation first, which a test reproduces.
  - **Tests:** `everyChangeHasAnExactUndoAndRedo` compares every row of every tag table, with each value's type, after
    undo and after redo for create, rename, colour, aliases, move, reorder, assign, remove, merge and delete.
  - **Scale:** the delete-and-undo test covers a tag with children, a colour, an alias, a custom order and assignments; the
    benchmark covers 100 000 assignments.
- **Undo is session-only and per window**, as approved. The window's `UndoManager` holds the states (about 24 bytes per
  assignment).
  - Changes and undos run strictly in order through `TagsModel`'s serial queue.
  - Every change registers with the browser window's `NSWindow.undoManager`, read from the window itself, because that is
    what Edit ▸ Undo reaches through the responder chain. The interactive checks found that neither SwiftUI's
    `\.undoManager` environment value nor a sheet's undo manager is that object; Undo stayed disabled with either.
  - An editor's Save (rename, colour, aliases, move) is one undo step.
  - Undoing after a scan removed some files skips their assignments, since the files no longer exist.
- **Merge** (offered when a rename collides): the survivor gets the files (keeping each file's earlier date), the
  children, and the aliases not already present or taken. The merged tag's name becomes an alias. The merged tag is then
  deleted. Undo restores both exactly (D4 case 17).

### Sidebar counts
A tag's badge counts the files selecting it shows: its own and its subtags', each once, ignored files left out.
- Counting every tag reads every assignment: 1.3 s for 1.1 million, in the background. It runs when the library opens
  and after a scan.
- After a tag change, only the tags it touched and their ancestors, before and after, are counted again: 1–33 ms. A test
  checks this incremental update against a full count after every kind of change, its undo and its redo.

### Interface
- **Sidebar:** a Tags section between Library and Locations.
  - The tree has disclosure triangles, colours, counts, and "No tags" with a New Tag… row when empty.
  - The ＋ button in the header creates a tag. ⌘⌫ (Delete) on a selected tag asks to delete it.
  - Context menu: New Subtag…, Rename…, Colour ▸, Move To…, Move to Top Level, Move Up, Move Down, Delete…. Dropping a
    tag on another moves it there; dropping it on the section header moves it to the top level.
- **Editor sheet:** Name, Inside (tree picker without the tag itself and its descendants), Colour (the 13 legacy palette
  tokens), and Aliases (comma-separated).
  - Validation shows as you type and disables Create or Save.
  - A duplicate name under a parent offers "Keep Both, Told Apart by “Parent”", which creates a disambiguated tag.
  - A rename collision offers Merge.
- **Manage Tags… (⇧⌘T):** every tag in tree order with counts and aliases. Search matches names and aliases (accents
  ignored) and shows each match's path. New, New Subtag, Edit, Delete and Show Files. Double-click edits; Delete asks
  first.
- **Library menu:** New Tag… (⌥⌘N; inside the tag shown, if any), Tags… (⌘T), Manage Tags… (⇧⌘T). Selecting a tag shows
  its results with the S4 grid and list, unchanged.
- **Accessibility:** rows and chips have labels that include counts and "on 3 of 7 files". A partial tag has an "Add to
  All Files" action. Colour swatches are labelled. Every action is reachable from the keyboard: ⌘T, Return to add the
  highlighted suggestion, ↑↓ through suggestions, Escape.

### Performance
Release build, M-series Mac, generated library: 250 000 files, 5 021 tags (20 roots × 10 × 24), 1.1 million assignments.
`TagBenchmarkTests`, median of 3–7 runs.

| Operation | Median |
|---|---|
| Tag graph load (5 021 tags) | 29 ms |
| Sidebar counts, all tags / after a change | 1 311 ms / 1–33 ms |
| Results: root tag (12 000 files through 240 descendants) / leaf / tag on 100 000 files / Untagged | 43 / 0.2 / 68 / 35 ms |
| Inspector: tags of 1 / 1 000 / 100 000 selected files | 0.0 / 1.5 / 105 ms |
| Autocomplete (5 021 tags) / live name check | 9.6 / 1.3 ms |
| Assign 1 tag to 10 000 / 100 000 files | 46 / 193 ms |
| Remove from 10 000 / 100 000 files | 40 / 179 ms |
| Undo of 10 000 / 100 000 assignments | 51 / 246 ms |
| Delete a tag on 100 000 files / its undo | 201 / 162 ms |
| Delete a root with 250 descendants | 66 ms |
| Move a 25-tag / 251-tag subtree | 60 / 64 ms |
| Create / rename (name checked against 5 000 tags) | 6.3 / 5.7 ms |

The roadmap's "10 000 files tagged in one action" takes 46 ms. No in-memory index was needed (D9). The 100 000-file
selection in the inspector (105 ms) misses the 16 ms target, but it runs off the main thread, and the chips show a progress
indicator until it returns.

### Deviations and limitations
- **Ligatures** stay distinct from their letters (see naming rules), against Unicode full case folding.
- **Several parents:** "Move to Top Level" on a tag with several stored parents removes all of its links. A move into
  another tag replaces only the link it was moved from.
- **Tags… (⌘T)** is a sheet, not a popover. The inspector uses tag chips with a search field, not an `NSTokenField`.
- **Reordering** uses Move Up and Move Down in the context menu; dragging between rows to reorder isn't supported.
  Dragging a tag onto another nests it.
- **Merge** is reached through a colliding rename (the editor and Manage Tags offer it); there is no separate Merge
  command.
- **Columns not edited:** `short_name`, `icon`, `is_category` and `is_hidden` are kept exactly as stored. Undo restores
  them.
- **Undo is in memory** for the window's session (approved). A persistent "Recently Deleted Tags" would need v3.
- **Badges after a scan** are recomputed in full (1.3 s at a million assignments, in the background). Until then they show
  the previous counts.
- **The app has no test target.** Rules and data live in CratesCore, with 48 tag tests. The interface was checked by
  scripted input on scratch libraries (below).

### Tests
- `TagNameTests`: cases 1–11.
- `TagNamingInLibraryTests`: cases 12–18 and stored normalisation.
- `TagStoreTests`, which covers:
  - create, rename and colour; duplicate names; live checks matching the store;
  - aliases; the hierarchy and its closure; a parent finding its descendants' files and counts;
  - moves, cycles, reordering, and multi-parent data read and kept;
  - bulk assignment and removal; dates kept; 10 000 files in one undoable action;
  - deleting a leaf, a tag with children and a top-level tag; disambiguation re-pointing and refusal;
  - rollback on failure; id reuse; exact undo and redo of every change; merges;
  - incremental counts against full counts; concurrent and repeated operations (20 creates and 40 bulk assigns at
    once, and the same name created 8 times at once: exactly one wins);
  - a 910-tag tree with 150 000 assignments.
- `TagLegacyCompatibilityTests`: the legacy fixture's Holiday ⊃ Beach loads. The legacy app's own query
  (`file_tags JOIN tag_closure`) returns the same files as Crates after a create, assign, move, and delete with undo.
- `TagBenchmarkTests` is opt-in (`CRATES_TAG_BENCH=1`). `DevelopmentLibraryTests` can seed sample tags
  (`CRATES_DEV_TAGS=<count>`).

### Interactive verification
Checked by scripted input on two scratch libraries opened with `-CratesDataDirectory`: "Tag Checks" (60 images, 8
tags) and "Many Tags" (30 000 files, 1 999 tags). After each step the tag tables were read (read-only) and compared row
for row with the expected state.
- Sidebar tree, colours and counts; selecting a tag shows its files and its subtags' files.
- Inspector chips: own tags removable, inherited ones dimmed. With several files selected, partial chips show "7 of 11",
  and clicking one adds the tag to the rest.
- Tags… (⌘T) on 11 files added exactly 11 rows and kept the selection.
- New Tag (⌥⌘N) refuses "FORESTS" beside "Forests" and offers to keep both told apart by their parent.
- Deleting a tag: Return chooses Cancel. Delete removes only that tag's rows, and its subtags move up with their files.
  A window showing the deleted tag goes back to All Files.
- Move to Top Level and dragging a tag onto another change only the moved links and the closure rows below them.
- Every undo and redo restored the tables exactly.
- Manage Tags (⇧⌘T) searches 1 999 tags as you type.
- S4 still works: list view, Quick Look and sorting.

Problems found and fixed during these checks:
- Undo stayed disabled; it now registers with the window's undo manager (see Deletion and undo).
- ⌥⌘T was dropped by the system, because macOS reserves it for Show/Hide Toolbar; Manage Tags moved to ⇧⌘T.
- A cancelled launch-time read was shown as an error; the graph now loads in a task of its own.
- The deletion message read "Its 3 subtag,"; it is now spelled out for one and for several.
- Sidebar rows scrolled under the Add Folders bar; the bars now cover them.
- The tag editor sheet had no visible title.

## S6 notes (2026-12-18)
S6 adds search by tags (AND / OR / NOT through the hierarchy) with kind, location and date filters, shown in the S4 results
component. No schema change and no migration: everything reads the v2 tables and indexes.

### Components
- **`LibrarySearch`** (CratesCore, `Search/`): a value holding included tags with `tagMatch` (`.all` or `.any`), excluded
  tags, kinds, a location and a date range, with `include`, `exclude`, `remove` and `removeUnknown` for editing.
- **`ResultSource.search(LibrarySearch)`**: one more source, so the grid, list, thumbnails, Quick Look, drag-out, selection,
  sorting and paging work unchanged. The grid and list know nothing about searches.
- **`ResultQueryCompiler+Search`**: the SQL, and `SearchPlan.prepare`, which drops tags that no longer exist and chooses how
  each set of tags is evaluated (below). `Library.resultSet` prepares a search, then compiles it as before: the result is
  the full ordered list of matching ids, and rows are loaded a page at a time (S4).
- **App:** `SidebarItem.search`, `BrowserModel.search` (the window's search) and `SearchBar` above the results. The only
  change to the results component is `ResultsModel.show(_:refining:)`: a host can say a new source refines the one shown,
  so the selected files that still match stay selected and the scroll position holds.

### Semantics
| Search | Finds |
|---|---|
| Animals | files tagged Animals, or any tag inside it (Cat, Kitten, Dog), each file once |
| Cat **and** Dog (All, the default) | files with something under Cat and something under Dog |
| Animals **and** Cat | the same as Cat: everything under Cat is also under Animals |
| Dog **or** Paris (Any) | files with something under either |
| Animals, **not** Cat | files under Animals with nothing under Cat (a file tagged Kitten and Dog is left out) |
| **not** Places | every file except those under Places, Paris included |
| Cat, not Cat | nothing: exclusion wins |
| Places, images, in "Trips", modified in the last 30 days | every constraint must hold |
| nothing set | every file, as All Files (and the same fast plan) |

- Kinds: any of those chosen. A file with no stored kind counts as Other.
- Location: a root, or a folder and every folder inside it ("Trips" includes "Trips/Paris", not "Trips2").
- Date: modified (`mtime`), created (`btime`) or added (`added_at`), from a start (inclusive) to an end (exclusive). Files
  without that date never match a range on it (some files have no creation date).
- The toolbar's Filter by Name still applies on top, as everywhere.
- **Stale searches:** a tag deleted after it was added to a search is dropped, as if never chosen, rather than making an
  AND match nothing. Renamed tags keep matching (searches hold ids). Moving a tag changes what its old and new ancestors
  find at once. The window also removes deleted tags and removed folders from the search it shows, and says so (below).
- Ignored files are never found.

### SQL and plans
Every value is bound; id and kind lists travel as one JSON array each (`json_each`), so the SQL text depends only on which
constraints are set and on the plan. A tag term expands through `tag_closure` (plus its own id, so a missing self row
changes nothing).
- **AND of several tags:** assignments in the terms' subtrees grouped by file, kept when they reach every term:
  `GROUP BY file_id HAVING COUNT(DISTINCT term) = n`. A tag below two terms counts for both.
- **OR, a single tag, and NOT** each use one set of tags, evaluated in one of two ways:
  - *Set:* `f.id [NOT] IN (SELECT file_id FROM file_tags WHERE tag_id IN subtrees)`. It reads only the matching assignments
    (through `file_tags_by_tag`), so its cost grows with them: 0.2 ms for a leaf, 22 ms for a tag reaching 43 000 files,
    256 ms for tags covering 900 000 assignments.
  - *Per file:* `[NOT] EXISTS (SELECT 1 FROM file_tags ft WHERE ft.file_id = f.id AND +ft.tag_id IN subtrees)`, which checks
    each file's own few tags. It costs 60–130 ms whatever the terms, so it wins only for very broad ones. The `+` matters:
    without it SQLite probes the primary key once per tag in the set for every file (seconds).
  - `prepare` counts the matching assignments, stopping at twice the number of files, and chooses *per file* past that
    (the measured crossover). The count costs at most 9 ms at 250 000 files. Tests force each plan and compare.
- Kind uses `files_by_kind`'s column; location the `(root_id, rel_path)` range; dates compare stored milliseconds.
- No in-memory index was needed: every measured search meets its target in SQLite (below).

### Performance
`SearchBenchmarkTests` (opt-in, `CRATES_SEARCH_BENCH=1`, release build). **Generated data**, not a real library, built in a
temporary folder:
- 250 000 files in 2 roots and 400 folders, 60 % images and the rest videos, PDFs, documents, audio and other, with dates
  spread over 5 years (10 % without a creation date);
- 5 020 tags (20 top-level × 10 × 24 leaves), 4 leaf tags on 90 % of files, plus "Photos" (60 % of files), "Big"
  (100 000) and "Favourites" (5 %): 1 159 063 assignments;
- no `ANALYZE`, like a real library.

Each figure is the median of 7 runs on an M-series Mac (SQLite 3.54), timed from the call to the returned ids (the full
ordered list, newest first, as the app asks):

| Typical search (target < 100 ms) | Matches | Median |
|---|---|---|
| One leaf tag | 210 | 0.2 ms |
| One top-level tag (240 descendants) | 42 731 | 22 ms |
| Two top-level tags, AND | 7 365 | 21 ms |
| Top-level tag AND a leaf elsewhere | 0 | 9 ms |
| Three leaves, AND | 0 | 0.2 ms |
| Parent AND its own child | 4 686 | 13 ms |
| Big (100 000) AND a top-level tag | 17 243 | 31 ms |
| Photos (150 000) AND Favourites | 12 500 | 38 ms |
| Top-level tag NOT Big | 26 427 | 31 ms |
| Tag NOT a sibling | 3 867 | 4 ms |
| Top-level tag, images, modified in the last year | 5 449 | 18 ms |
| Big AND images | 60 000 | 24 ms |
| Top-level tag in one folder and below | 156 | 11 ms |
| Favourites, videos or PDFs, NOT a top-level tag | 0 | 20 ms |
| Two top-level tags, OR | 81 212 | 43 ms |

| Broad search (target < 250 ms) | Matches | Median |
|---|---|---|
| OR of 10 top-level tags | 212 416 | 152 ms |
| OR of all 20 top-level tags | 225 000 | 116 ms |
| Photos OR Big | 190 000 | 66 ms |
| NOT Big | 150 000 | 58 ms |
| NOT Photos, NOT Favourites | 100 000 | 58 ms |
| Images only | 150 000 | 39 ms |
| Added in the last 30 days | 19 375 | 18 ms |
| Photos AND Big, NOT Favourites | 55 000 | 64 ms |
| OR of 10 top-level tags, images, last year | 25 960 | 129 ms |
| Empty search (every file) | 250 000 | 12 ms |

| Other | Median |
|---|---|
| The same search sorted by name / size / kind | 46 / 45 / 47 ms |
| With Filter by Name on top ("file-12", 1 124 matches) | 45 ms |
| Tag suggestions while typing (target < 16 ms) | 9.6 ms |
| First page of rows (200 files) | 0.4 ms |

Before the plan choice, the OR of all 20 top-level tags took 239 ms (worst 245 ms). Real libraries have not been measured
(D9): their shape decides whether S11 needs the `TagIndex` upgrade path.

### Interface
- **Opening it:** Library ▸ Search Library (⌥⌘F) or the toolbar's search button. From a tag it starts a search for that tag;
  from a folder, a search within it; from anywhere else it shows the window's search as it was left. A tag's context menu
  offers Search for Files Tagged "…" (and, while searching, Add to Search and Exclude from Search). A tag dragged from the
  sidebar onto the search bar joins it.
- **The search bar** above the results shows every constraint:
  - All / Any (enabled with two tags or more);
  - the tags as chips: excluded ones struck through with a minus, and each chip's menu switches it between included and
    excluded;
  - a field with suggestions (names, aliases and paths, ↑↓ and Return). Typing "-" first excludes the tag, and Delete in
    the empty field removes the last tag;
  - Kind (several at once), In (Anywhere, a root, or the folder the search started in), and Date (Modified, Created or
    Added; Today, Last 7 Days, Last 30 Days, Last 12 Months, This Year, or a custom range of days);
  - Clear.
- Edits show after 80 ms, keep the selected files that still match and the scroll position, and never navigate. Back
  leaves the search, and Forward or ⌥⌘F returns to it unchanged.
- Empty states say why nothing matches and offer Clear Search.
- **Deleted tags:** when tags in the search are deleted, a notice at the top of the search bar names them and, if no
  tags are left, says the search now shows all files (or every file matching its other filters). The semantics don't
  change: the tags are gone from the search. Once they exist again (Undo of the deletion), the notice offers Restore,
  which puts each back in its list (included or excluded) at its position, keeping every other constraint; tags still
  deleted stay in the notice. Its close button or any edit of the search ends it. Several deletions add to one notice.
  The record is `RemovedSearchTags` (CratesCore); the browser keeps the search's tag names so a deleted one can be named.

### Deviations and limitations
- **No text syntax and no nested groups.** The roadmap's S6 row planned a full `Query` AST and a typed syntax
  (`#cat -#archived kind:image`). S6 implements the structured search the approved semantics describe: one AND/OR group of
  tags, exclusions, and filters. The field takes a leading "-" to exclude. A nested AST and a parser can be added when
  saved searches or a rule builder (S7) need them; `LibrarySearch` would become one of its forms.
- **Filters offered:** kind, location and date. Size, extension and status exist in the schema but aren't offered (status
  has its own place, Missing & Offline); dimensions, duration and rating aren't filled by the scanner yet (S8).
- **Location** offers roots, and the folder a search was started from; choosing any folder from the search bar is not yet
  possible.
- **Dates** are absolute once chosen: "Last 7 Days" is stored as a start date; saved relative dates are S7.
- **Live results:** results reload after scans and tag changes, as in S4 and S5, rather than through `ValueObservation`.
- **No search history.** One search per window, kept for the window's session.

### Tests
- `SearchTests` (20 tests):
  - AND, OR and NOT; parents and descendants; several parents; a parent with its own child; duplicates;
  - include and exclude combinations, and exclusion winning;
  - kinds (with files that have no kind), locations (subfolders, a sibling with the same prefix, other roots), and dates
    (open and closed ranges, files without a creation date);
  - every constraint together, and with the name filter;
  - empty and cleared searches against All Files in four orders;
  - deleted and renamed tags, moved tags, pruning, ignored files; sorting and pages;
  - SQL that never contains values;
  - the plan choice;
  - 300 random searches on a random tree, each compared with a direct evaluation over the tag graph under both plans.
- `SearchRemovedTagsTests` (9 tests): the notice after deleting the only tag, several tags, and tags one after
  another in different orders; Restore putting tags back exactly, only those that exist again, without duplicates; an
  edit ending the notice; a removed folder alone giving none; and delete, Undo and Restore against a library database.
- `SearchLegacyCompatibilityTests`: the legacy fixture's Holiday ⊃ Beach found as the legacy app's own query finds it;
  the schema stays at v2.
- `SearchBenchmarkTests` (opt-in), above.

### Interactive verification
Checked with scripted input on a copy of a scratch library (106 files of 13 types, 14 tags in three levels, 66
assignments), opened with `-CratesDataDirectory`. After each step, the count shown was compared with the same search
written by hand in SQL on the database, read-only.
- ⌥⌘F from All Files opens an empty search showing all 106 files.
- Typing "nat" suggests Nature, and Return adds it. "-for" then excludes Forests: 9 files.
- Adding Places gives 1 file with All and 23 with Any; Kind ▸ Images gives 18.
- Removing a tag keeps the selected file selected ("1 of 22 files selected").
- A chip's menu switches Places to excluded: 11. The file that no longer matched left the selection.
- Back goes to All Files; Forward returns to the search unchanged.
- ⌥⌘F from a tag starts a search for it (Recipes, 10); from a folder, a search within it.
- The tag context menu's Add to Search, with Recipes AND To Review, gives 0 files and the empty state.
- Deleting To Review while it is in the search drops its chip, and the search shows Recipes again. Undo restores the tag
  tables exactly.
- Modified: Today gives 0 and Last 7 Days gives 10 (the files date from the day before).
- In the search, list view, the inspector and Quick Look (⌘Y) work, and Clear resets every filter.
- Removing Favourites from a file in the inspector takes it out of a Favourites search at once (7 to 6, and the badge too).
  Undo puts it back.
- Searching never wrote to the database: the tag tables were unchanged and the WAL stayed empty until a tag was changed.
- Deleted-tag notice (on a fresh copy):
  - Deleting Recipes, the search's only tag: the notice names it and says the search shows all files (106); no Restore.
  - Undo: Restore appears; Restore brings back the chip and the 10 files.
  - Recipes AND Favourites NOT To Review (1 file): deleting Favourites, then To Review, gives one notice naming both.
    One Undo brings back To Review; Restore returns it as excluded, and the notice keeps Favourites, without Restore.
    A second Undo and Restore return the search exactly, 1 file.
  - The close button dismisses it; after Undo it doesn't return and the tag isn't added back.
  - Recipes with Kind: Documents, then deleting Recipes: the notice says the search no longer filters by tag and shows
    every file matching its other filters (29). Clear ends it.
  - After the Undos the tag tables were identical to the start.

## S7 notes (2026-12-18)
S7 adds manual collections and saved searches: two separate product concepts with separate models, stored in the v2
`collections` table that the schema already had. **No schema change and no migration.** Decisions approved 2026-12-18
(S7 proposal, update 1).

### Storage
| | Collection | Saved search |
|---|---|---|
| `collections.kind` | `manual` | `smart` |
| Contents | its files, in `collection_items` (`position` = Collection Order) | none: criteria in `collections.query` (JSON, below) |
| `collections.sort` | unused (Collection Order is the default sort in a collection) | the saved sort, as `ResultSort` JSON |
| Sidebar | Collections section, after Tags | Saved Searches section, under Library (shown once there is one) |

- Both are flat (`parent_id` stays NULL); rows of kind `folder` or with other kinds, written by other tools, are ignored.
- Names follow the tag rules (`TagName`: normalised, unique ignoring case and width) **within each kind**: a collection
  and a saved search may share a name.
- `position` orders each sidebar section; moves renumber the section.
- One write path (`Library+Collections`, `Library+SavedSearches`): every change is one transaction that returns exact Undo
  and Redo states (`CollectionRestorePoint`: the scoped `collections` rows and memberships, restored by upsert, never
  `INSERT OR REPLACE`, which would cascade). Undo of a deleted collection brings back its files in order, skipping files no
  longer in the library.
- Membership reads probe the primary key `(collection_id, file_id)`: the v2 schema has no index on `file_id`, and the IN
  form (`collection_id IN (…) AND file_id IN (…)`) lets SQLite use the key where a join scanned every membership.

### Id high-water marks
Tags, roots and collections have `INTEGER PRIMARY KEY` ids without AUTOINCREMENT, so SQLite gives a new row `MAX(id) + 1`
and deleting the newest row frees its id. Anything that keeps an id (a saved search naming a tag or a folder, an Undo in
another window) could then reach a different row. Crates keeps one mark per table in the existing `meta` table
(`crates.next_tags_id`, `crates.next_roots_id`, `crates.next_collections_id`):
- `createTag`, `addRoot` and every collection insert take `max(mark, MAX(id) + 1)` as an explicit id and raise the mark,
  in the same transaction.
- Undo and Redo restore rows with their own ids (all below the mark) and never write the mark, so it never moves back.
- Saving a search raises the tag and root marks over every id in use (`cover`), so ids in libraries written before S7 (or
  by the legacy app, which reuses `MAX(id) + 1` for roots) are protected from then on.
- S5 behaviour that changed on purpose: a tag created after the newest tag was deleted no longer gets its id (the S5 test
  that recorded SQLite's reuse now checks the opposite).

### Saved-search criteria (`SavedSearchQuery`, JSON version 1)
```json
{"version": 1, "description": "…", "tagMatch": "all",
 "includedTags": [{"id": 5, "created": 1797528409487, "name": "Nature"}], "excludedTags": [],
 "kinds": ["image"],
 "location": {"root": {"id": 1, "added": 1797528409481, "volume": "<volume UUID>", "path": "<root path on the volume>",
                       "name": "Sample Files"},
              "path": "Audio", "anchors": [{"file": 1, "path": "forest-ambience.m4a"}]},
 "date": {"field": "modified", "preset": "last7Days"}}
```
- **Tags by identity:** id plus `created_at`; the name is what it was, shown when the tag is missing. Same id and
  `created_at` with another name is a rename (still the tag). Anything else is missing.
- **Folders by identity:** the root must match id, `added_at`, volume UUID and path; otherwise the location is missing.
  Up to 16 **anchor** files (oldest ids in the folder at save time) record where the folder's files were; files keep their
  ids when moved or renamed (S2), so anchors find a renamed folder.
- **Dates:** presets (Today, Last 7 Days, Last 30 Days, Last 12 Months, This Year) are stored as presets and worked out
  each time the search runs, from local midnight; custom ranges are stored as fixed milliseconds. The window's own search
  (S6) now uses the same relative presets.
- A newer `version` or unreadable JSON makes the saved search match nothing, with a warning; nothing is rewritten.

### Never widening
A saved search runs as a `LibrarySearch` with `strictTags` set and a `missing` part holding what it names that can't be
found (`SearchPlan.prepare` decides; the SQL becomes `WHERE 0` when it must match nothing):
| Missing | All (AND) | Any (OR) |
|---|---|---|
| an included tag | matches nothing | that tag contributes nothing; the others still find files |
| every included tag | matches nothing | matches nothing (never "all files") |
| an excluded tag | ignored | ignored |
| the folder (any state but found) | matches nothing | matches nothing |

- Tags deleted while a saved search is open count as missing at once (`strictTags`), before anything is re-read.
- The S6 window search is unchanged: it drops deleted tags and says so (`RemovedSearchTags`).
- Saving keeps what is missing exactly as stored, so an unrelated edit never widens the search. Only explicit actions
  change it: **Remove Missing Tags**, **Update Location**, **Use This Folder**, **Choose Folder…**, or Clear, each then
  saved.

Location states, from the anchors still in the library (status not missing or ignored):
| State | When | Results | Repair |
|---|---|---|---|
| found | at least one anchor still in the folder (or a whole root, or no anchors saved) | as saved | |
| moved | no anchor in it; every anchor still there sits at the same relative path inside one other folder | nothing | Update Location |
| replaced | no anchor in it, but other files are | nothing | Use This Folder, Choose Folder… |
| not found | nothing in it | nothing | Choose Folder… |
| root missing | the root is gone or is another folder | nothing | Choose Folder… |

States follow the index, like the rest of the app: a rename on disk shows after the next scan.

### Interface
- **Collections:** sidebar section with counts, +, an empty-state button and a context menu (Rename…, Move Up/Down, New
  Collection…, Delete…); dropping files on a collection adds them, dragging a collection reorders. New Collection… (⇧⌘N),
  New Collection with Selection… (⌃⌘N), Add to Collection submenu in the results' context menu, Remove from Collection
  (⌫ in a collection, or the menus). The inspector lists a file's collections (or, for several files, how many of them
  each holds) with remove buttons and an Add to Collection menu. Deleting asks first ("N files will leave this
  collection. The files themselves are not affected. You can undo this."), as ⌫ on a selected sidebar row does.
- **Saved searches:** File ▸ Save Search… (⌘S) from the window's search, or the search bar's Save… button. Opening one
  shows its criteria in the S6 search bar with a header (name, description). Edits apply to the results at once but stay
  in that window: an **Edited** badge, **Revert** and **Save**, the note "Changes apply to this window only and are lost
  when it closes", the window subtitle "Library — Edited" (the title already names the search; changed on review from
  the proposal's "Name — Edited"), and a dot on the sidebar row. File ▸ Save (⌘S), Save as New Search… (⇧⌘S; the
  original keeps what it had stored) and Revert to Saved. The sort is part of the search: changing it is an edit, and
  Save stores it (approved on review).
- **Unsaved edits:** closing the window, quitting, or switching the window to another library asks "Save changes to the
  saved search “Name”?" (Save / Don't Save / Cancel), or for several, Save All / Discard / Cancel. The close prompt uses a
  forwarding window delegate (`WindowCloseGuard`) in front of SwiftUI's; quitting uses the app delegate.
- **Warnings:** a yellow bar per problem with its repair button; missing tags show as dashed chips; a warning triangle on
  the sidebar row (checked again when collections, tags, the index or the roots change).
- Rename…, Duplicate ("Name copy"), Move Up/Down and Delete… (asks first) in the row's context menu. Every change to a
  collection or saved search is undoable from the window's Edit menu.

### Performance
`CollectionBenchmarkTests` (opt-in, `CRATES_COLLECTIONS_BENCH=1`, release build), **generated data**: 250 000 files,
500 collections with 889 294 memberships (three of 100 000, 50 000 and 20 000 files), 5 broad tags (125 000 down to
42 000 files) and 50 saved searches of two tags in a folder. Median of 7 runs, from the public API call to its return:
| Operation | Median |
|---|---|
| open a collection of 100 000 files, Collection Order / newest first | 37.0 / 22.1 ms |
| open a collection of about 2 000 files | 0.5 ms |
| sidebar: every collection / file counts of every collection | 0.4 / 16.1 ms |
| inspector: collections of 1 file / of 200 selected files | 0.3 / 17.7 ms |
| add / remove 10 000 files | 22.2 / 14.3 ms |
| delete a collection of 100 000 files / undo that | 66.5 / 134.7 ms |
| check 50 saved searches (sidebar warnings) / read one | 3.1 / 0.1 ms |
| open a saved search (2 broad tags AND, in a folder; 63 files) | 20.8 ms |
| open a saved search with a missing tag | 0.0 ms |
| save a saved search | 0.5 ms |

- The sidebar's counts first joined each membership to its file (470 ms); they now count memberships alone and subtract
  ignored files by key probes.
- The anchor lookup needed `+root_id` / `+status`: without them SQLite scanned the whole root through
  `(root_id, rel_path)` (8.4 ms per saved search, 416 ms for 50).
- The inspector's count for 200 files (17.7 ms) is just over a 16 ms frame; it runs off the main thread, after the
  selection settles.

### Deviations and limitations
- Flat, not nested (the roadmap said "ordered, nested"): approved.
- Manual reordering of files inside a collection is deferred; Collection Order is the order files were added.
- Saved-search edits are per window and per session; they are not kept across launches (approved).
- Folder repair is never automatic; states follow the index (a rename shows after the next scan).
- **Close-prompt compatibility risk (accepted on review):** SwiftUI offers no `windowShouldClose` hook, so
  `WindowCloseGuard` puts itself in front of the delegate SwiftUI gives the window and forwards every other delegate
  message to it (`forwardingTarget(for:)`, `responds(to:)`), installing itself again whenever the window is reported.
  It relies on SwiftUI tolerating a different object as the window's delegate. A future SwiftUI release that checks
  its delegate's identity, or stops forwarding, could break window behaviour or skip the prompt. Re-check the close
  prompt (and ordinary window behaviour: toolbar, full screen, restoration) on each new macOS release; the quit and
  library-switch prompts don't depend on it.

### Tests
256 tests in 33 suites. New: `CollectionTests` (13: create, rename, order, unique names per kind, adding and removing,
saved searches refuse files, delete with exact undo, the mark never reused or lowered, one window's Undo can't overwrite
another collection, results sorting and paging, inspector membership with its query plan, root removal, legacy rows
ignored) and `SavedSearchTests` (25: round trip, description and sort, every missing-tag case for All and Any, missing
excluded tags, deletion while open, undo of the deletion, rename versus reused id, saving keeps missing parts, the five
location states and repair, relative presets including midnight, daylight saving and the turn of the year, newer and
unreadable JSON, names per kind, save/duplicate/delete undo, tag and root id marks).

### Interactive verification
On scratch copies of a demo library (`-CratesDataDirectory` in the scratchpad), Debug build: collections created with
⇧⌘N and ⌃⌘N, the Add to Collection submenu, inspector chips, ⌫ removal and Undo, deletion with its alert and Undo; a
window search saved with ⌘S; edits showing Edited, the subtitle and the sidebar dot; Revert; Save (stored JSON checked);
a deleted included tag giving the warning, a dashed chip, the sidebar triangle and no files, then Undo restoring all;
the close prompt (Cancel) and the quit prompt (Don't Save, stored search unchanged); a folder renamed in the scratch
index detected as moved, Update Location, Save (path and anchors checked); Duplicate and Undo. Real data untouched
(compared with the baseline; 1 572 thumbnail markers present).

## Product direction: tag-first discovery (approved 2026-12-14)
*Status: approved 2026-12-14, with the amendments recorded in [Decisions](#decisions-approved-2026-12-14) (D3, D5, D7) and the
[backup and undo policy](#backup-and-undo-policy). Tag management (S5) is implemented; see
[S5 notes](#s5-notes-2026-12-17); search by tags (S6) is implemented, see [S6 notes](#s6-notes-2026-12-18). Collections (S7) and
later milestones are not yet.*

### What Crates is
Crates is a native macOS app for **organising and discovering files through tags**. The workflow it is built around:
1. Add existing folders and drives to a library.
2. Crates indexes the files where they are, never moving or modifying them.
3. Assign descriptive tags to files, one at a time or in bulk.
4. Organise tags into hierarchies (a tag can have parents; searching a parent finds its descendants' files).
5. Search by picking or typing tags, combined with AND, OR and NOT, and with file type and other metadata.
6. See the matching files visually, as a thumbnail grid or a list.
7. Preview, inspect and open the results.

The user never needs to remember where a file is stored. **Folders are sources of files and a secondary way to browse**; the
S3 folder browser stays, but it is no longer the centre of the app. Eagle and TagStudio are workflow references only: nothing
of their code, assets or branding is used.

### What the code has today (verified 2026-12-14)
- **Files:** one row per file in `files`, keyed by `id INTEGER PRIMARY KEY`, unique per library across all roots. A file's
  location is `(root_id, rel_path)`, unique, with `rel_path` stored byte-exact. Roots can't overlap (`Library.addRoot`
  refuses a folder inside or around another root on the same volume), so a physical file has exactly one row.
- **Identity survives change:** the scanner never deletes rows. Renamed and moved files are relinked and keep their `id`
  (S2); vanished files are marked `missing`, unplugged drives `offline`. So anything attached to `files.id` (tags, fields,
  collection membership) survives renames, moves within a volume and unplugging. Rows are deleted only when a root is
  removed (`ON DELETE CASCADE`; Crates has no root removal yet, the legacy app does). A move **to another drive** currently
  produces a new row and leaves the tags on the old, missing one: hash-based relinking (cascade step 2, §2.6) fixes that.
- **Tags already exist in the schema** (`library-0001.sql`, shared with the legacy app): `tags` (name, short name, colour,
  icon, category and hidden flags, disambiguation parent, sort order), `tag_aliases`, `tag_edges` (parent → child, a DAG:
  several parents allowed, self-edges rejected by a `CHECK`), `tag_closure` (every ancestor/descendant pair **including a
  `(tag, tag, 0)` self row**), and `file_tags` (many-to-many, primary key `(file_id, tag_id)`, index `(tag_id, file_id)`).
  Foreign keys are enforced in both apps, so deleting a file row or a tag removes its assignments.
- **Nothing in Crates reads or writes tags yet**, apart from the registry's tag count per library. The legacy app only reads
  them: a tag source that includes descendants through `tag_closure`, an "untagged" source, and per-file tag ids. Its UI has no
  way to create or assign tags. The test fixture has two tags (`Holiday` ⊃ `Beach`) and three assignments.
- **Schema version:** both apps are at `library.db` v2 and `app.db` v1. Each refuses a database newer than it knows, and
  `SchemaParityTests` keeps Crates' migration scripts identical to the legacy ones. A Crates migration to v3 would therefore
  stop the legacy app from opening that library.
- **App:** `FileItem` (CratesCore) and the S3 inspector have no tags. The inspector is a grouped `Form` with one section per
  subject, so a "Tags" section slots in for one file and for a multiple selection.


### Tag data model
**The existing v2 tables are sufficient. Tags need no migration** (D2). The rules below are enforced by one write path in
CratesCore, `TagStore`, inside write transactions; the legacy app never writes tags (its code has no insert into any tag
table outside a test), so there is no second writer to bypass them.

| Rule | How |
|---|---|
| Stable identity | `tags.id` never changes; renaming edits `name` only. Undo re-inserts deleted rows with their old ids. |
| Valid names | Stored in NFC. Trimmed; runs of white space collapsed to one space; non-empty; at most 120 Unicode scalars; no control characters, newlines, zero-width spaces, byte-order marks or bidirectional controls (ZWJ and ZWNJ stay allowed, for emoji and scripts that need them). |
| Unique names (D4) | No two tags with the same **name key**, unless their `disambig_parent_id` differs ("Mercury (Planets)" and "Mercury (Elements)"). Name key = NFC of the name after locale-independent full Unicode case folding and width folding; diacritics are kept, so "Café" and "Cafe" are different tags. Aliases share the namespace. See [Tag-name tests](#tag-name-tests-d4). |
| One parent (D5) | A tag has at most one parent. Nesting a tag moves it: its old edge is removed and the new one added in one transaction. Several parents in existing data are read and kept (see [Single-parent hierarchy](#single-parent-hierarchy-d5)). |
| No cycles | Moving `c` under `p` is refused when `tag_closure` already holds `(c, p)` (p is c itself or one of its descendants); self-edges are also refused by the schema. |
| Closure is exact | Every tag has its self row; `tag_closure` equals the transitive closure of `tag_edges`, `depth` = path length. A move deletes the rows linking `c`'s subtree to its old ancestors and inserts (new ancestors × subtree). Same transaction as the edge change. |
| Implied parents (D8) | Tagging a file `Beach` does not also store `Holiday`: the closure makes `Holiday` searches find it. The inspector shows implied parents dimmed. |
| Deleting a tag (D7) | Confirmed, one transaction. The tag's own assignments are removed (never moved to another tag); children move to its parent or become top-level, keeping their assignments; exact undo. See [Deleting a tag](#deleting-a-tag-d7). |
| Merging | Assignments, children and aliases move to the surviving tag; the merged tag's name becomes an alias. Exactly undoable, like deletion. |
| Colours | Legacy palette tokens (`blue`, …), shown with the system colours. |

`TagGraph` holds an in-memory snapshot of all tags, aliases, edges and closure (a few thousand rows): it serves the sidebar
tree, autocomplete (names and aliases, with paths such as "Animals › Cat") and validation, and is reloaded after each write.
Autocomplete matches diacritic-insensitively ("cafe" suggests "Café") even though uniqueness is diacritic-sensitive.
Assignments are written in batches (`INSERT OR IGNORE` / `DELETE` of `(file_id, tag_id)` pairs), one transaction per action.

Deferred to a later migration (v3, when the legacy app no longer needs to open libraries): a stored `tags.name_key` with a
unique index as a database-level safety net, a unique index on `tag_edges(child_id)` for D5, and `tags.uuid` for stable
identity in exports and sidecars (D2). SQLite reuses the highest rowid after a deletion (`INTEGER PRIMARY KEY` without
`AUTOINCREMENT`), which is harmless inside one library but is why exported files must not rely on `tags.id`.

#### Single-parent hierarchy (D5)
The schema was designed for several parents: `tag_edges` has the primary key `(parent_id, child_id)` and nothing stops a tag
having two rows as a child. Choosing one parent for the first version has these implications, and needs **no schema or data
change**:
- **Enforced in `TagStore`, not by the database.** "Nest under" is a move, never an extra edge. Until v3 a unique index on
  `tag_edges(child_id)` can't be added: it would be a migration, and the legacy app refuses newer schemas (D2–D3).
- **Existing data is left as it is.** No current writer creates a second parent (the legacy app writes no tags; Crates will
  only move), so multi-parent tags can only come from a hand-edited or imported database. Crates opens such a library
  unchanged: the closure stays valid (it is defined for a DAG), searches still include descendants through every parent,
  and the sidebar shows the tag once, under its first parent by sort order, marked "also under …". Crates never removes an
  edge on its own; the user can pick one parent in the Tag Manager, an ordinary undoable edit. Before a v3 unique index,
  the migration must find such tags and stop with an explanation rather than choose for the user.
- **Simpler maintenance and UI.** Each tag has one path ("Animals › Cat"), so the closure is a tree, a move rewrites one
  subtree, and the sidebar, autocomplete paths and breadcrumbs need no duplicate rows. Deletion has a single parent to hand
  children to.
- **Reversible.** Allowing several parents later is a rule change in `TagStore` and the UI, with no migration, as long as the
  v3 index on `child_id` hasn't been added by then.

#### Deleting a tag (D7)
Deleting a tag removes that tag and only that tag. Example, with Nature as a top-level tag:

```
Before                      After deleting Nature
Nature                      Mountains   (top level, its files unchanged)
├─ Mountains                Forests     (top level, its files unchanged)
└─ Forests
```

- **The tag's own assignments are removed, never transferred.** Files tagged *Nature* lose that tag and keep all their other
  tags. They are not re-tagged with the parent or any other tag.
- **Children and their subtrees stay intact**, with every assignment they have. If the deleted tag has a parent, the children
  move to that parent (*Earth ›* Nature › Mountains becomes *Earth ›* Mountains); if not, they become top-level tags. Under the
  single-parent rule (D5) this can't create a second parent or a cycle. In legacy data where a child also has another parent,
  it just loses the edge to the deleted tag; where the deleted tag itself has several parents, the children go to the one the
  sidebar shows it under.
- **Consequence, shown before confirming:** a file tagged only *Nature*, under a parent *Earth*, was found by an *Earth*
  search through the hierarchy; after the deletion it isn't. Files tagged with a child (*Mountains*) still are.
- **Confirmation** names what happens: "Delete "Nature"? Its 2 subtags, Mountains and Forests, become top-level tags and keep
  their files. 1 240 files will lose the tag "Nature"; 85 of them will have no tags left." (With a parent: "…move to
  "Earth"…".) Delete is never the default button.
- **One transaction:** removing the assignments, aliases and edges, re-attaching the children, rewriting the closure of their
  subtrees and deleting the tag row happen in a single write transaction: all or nothing.
- **Exact undo:** in the same transaction, before changing anything, `TagStore` captures the tag row (id, name, short name,
  colour, icon, flags, disambiguation parent, sort order, `created_at`), its aliases, its parent edge, its children's ids and
  the edges they had, its `file_tags` rows with their `added_at`, and the ids of tags whose `disambig_parent_id` pointed to it
  (the schema sets those to NULL). Undo, in one transaction, re-inserts the tag with its old id, restores its aliases, its
  parent edge and its children under it (removing the edges the deletion added), rebuilds the closure of the affected
  subtree, restores every assignment with its original `added_at`, and restores the disambiguation pointers. Every tag table
  ends byte-for-byte equal to its state before the deletion; the S5 tests compare them.
- **Disambiguation:** if deleting a tag would leave two tags it disambiguated with the same name key, the deletion re-points
  them to the deleted tag's parent when that keeps names unique, and is otherwise refused with an explanation.

#### Tag-name tests (D4)
D4 is approved subject to these tests passing in S5, before any tag UI ships. Each pins one behaviour:

| Case | Example | Expected |
|---|---|---|
| Canonical equivalence | "Café" in NFC vs NFD (`e` + U+0301) | Same tag; stored NFC |
| Case | "Beach" vs "beach" vs "BEACH" | Same tag |
| Full case folding | "Straße" vs "STRASSE" vs "strasse" | Same tag (ß folds to ss) |
| Locale independence | "Istanbul" vs "İstanbul" vs "ıstanbul", on Turkish and English locales | "Istanbul" = "istanbul"; "İstanbul" (U+0130) and "ıstanbul" (U+0131) are distinct tags; identical on every locale |
| Width | "ＡＢＣ" vs "ABC"; "ｶﾒﾗ" vs "カメラ" | Same tag |
| Other compatibility forms | "ﬁle" vs "file"; "x²" vs "x2" | Different tags (only width is folded) |
| Diacritics | "Café" vs "Cafe"; "Résumé" vs "Resume" | Different tags; autocomplete suggests both |
| White space | " Beach ", "Beach  Day" vs "Beach Day" | Trimmed; inner runs collapsed; same tag |
| Invisible characters | "Ca\u{200B}t", "\u{FEFF}Cat", "Cat\u{202E}" | Refused as invalid |
| Emoji | "👩‍💻" (ZWJ sequence), "🏳️‍🌈" | Accepted, counted in scalars toward the 120 limit |
| Length | 120 and 121 scalars, measured after NFC | Accepted / refused |
| Alias = another tag's name | alias "Seaside" when tag "Seaside" exists | Refused, naming the other tag |
| Alias = another tag's alias, after folding | "SEASIDE" vs alias "seaside" | Refused |
| Alias = own name | "Beach" on "Beach" | Ignored (no row) |
| Rename onto an alias | rename "Shore" to "Seaside", an alias of "Beach" | Refused; offers Merge into "Beach" |
| Disambiguated duplicates | "Mercury" under Planets and under Elements | Allowed; a third "Mercury" under Planets refused |
| Merge with overlapping aliases | both tags have alias "sea" | Survivor keeps one; undo restores both exactly |
| Existing duplicates in a database | fixture with "Beach" and "beach" | Both opened and shown; new collisions refused; renaming either offers Merge |

### Search architecture
One `Query` AST (§2.7) serves the search field, the sidebar, filters and smart collections. Tag terms are
`Tag(id, includeDescendants: true)` by default (D6), so selecting a parent finds its descendants' files; an "exact tag" option
turns that off. Terms combine with `All` (AND, the default), `Any` (OR) and `Not`, and with metadata predicates: kind,
extension, location (root or folder), status, size, dates, name text (`fts_names`), later dimensions, duration, rating and
fields. The compiler emits parameterised SQL and returns the **full ordered list of matching file ids** (a result set); the
grid and list fetch row details by id for the visible range only.

Measured on a scratch database built from the real migration scripts (SQLite 3.54, Apple silicon, 250 000 files, 2 220 tags
in a 3-level DAG, 1.12 M assignments, 10 % untagged), full ordered id lists:

| Query | Matches | Time |
|---|---|---|
| One file's tags (inspector) | 5 | 0.04 ms |
| AND of three leaf tags | 0 | 2.7 ms |
| Broad tag (152 k files) AND narrow tag, via `GROUP BY … HAVING COUNT(DISTINCT term)` | 7 740 | 50 ms |
| Same, via one `IN (closure join)` per term | 7 740 | 65 ms |
| Broad tag AND kind = image AND size > 5 MB | 8 516 | 61 ms |
| Broad tag OR another | 157 536 | 81 ms |
| Broad tag NOT another | 144 672 | 91 ms |
| OR of 10 top-level tags (90 % of the library) | 224 986 | 214 ms |
| Untagged: `NOT EXISTS` / `NOT IN` / `EXCEPT` | 25 000 | 408 / 185 / 50 ms |
| Whole library sorted by date: index walk / sorter (`ORDER BY mtime+0`) | 250 000 | 163 / 46 ms |
| Files per tag, direct (`GROUP BY tag_id`) / including descendants, all tags | 1 954 / 2 174 tags | 21 / 490 ms |
| Bulk: tag 10 000 files, then untag them | | 37 ms |

Conclusions that shape the compiler:
- Typical tag searches (a few tags, with filters) take 3–92 ms on the **existing indexes**. No new index is needed for tags.
- **Sorting:** large result sets must be sorted by SQLite's sorter, not by walking `files_by_mtime` (3.5× faster at 250 k).
  A covering `(status, mtime, id)` index was tested and not chosen by the planner. Name sorting uses `files_by_name`.
- **Untagged** compiles to `EXCEPT`, never `NOT EXISTS`.
- **Sidebar counts** use direct counts (21 ms for all tags), and descendant-inclusive counts only for the tags on screen
  (≤ 44 ms each for the broadest), cached per index revision.
- **Upgrade path, only if real libraries need it (D9):** an in-memory `TagIndex` of posting lists. Loading all 1.12 M
  assignments took 30–37 ms in SQL, and a 10-way OR + AND + NOT over 250 k-file bitsets took 6–7 µs in Swift, so broad
  queries and all counts would become effectively instant. The database stays the source of truth.
- **Initial performance targets (D11)** at 250 k files: typical queries < 100 ms, broad ORs over most of the library
  < 250 ms, inspector and autocomplete < 16 ms. They replace the earlier blanket "< 50 ms", come from synthetic data, and are
  revisited in S6 and S11 against generated libraries shaped like real ones.

### Experience
- **Sidebar (D1):** *Library* (All Files, Untagged, Recently Added, Missing & Offline) · *Tags* (the hierarchy, with
  counts; drag files onto a tag to assign it, drag a tag onto another to move it there) · *Collections* (S7) · *Locations*
  (the S3 folder tree, now opening the same grid). A new window opens **All Files** as a grid. The S3 overview moves behind
  the library switcher (Library ▸ Overview).
- **Search field:** typing suggests tags (with aliases and paths) and kinds as tokens; Return adds the token. A filter bar
  under the toolbar shows the active terms, an **All / Any** switch, and per-token Exclude. Power users can type the text
  syntax (`#cat -#archived kind:image`).
- **Assigning tags:** the inspector's *Tags* section is a token field with autocomplete; a name that doesn't exist offers
  "Create tag". With several files selected it shows tags on all of them normally and tags on some of them dimmed with a
  count ("3 of 7"); one click applies to all or removes from all. ⌘T opens a "Tag Selection" popover for bulk tagging from
  the keyboard; dragging a selection onto a sidebar tag does the same. Everything is undoable.
- **Managing tags:** a Tag Manager window lists the whole hierarchy with counts for rename, merge, move, colour, aliases and
  delete, and for restructuring many tags at once. Simple edits are also in the sidebar's context menu.
- **Results:** the grid is the default view; list view for columns. Space opens Quick Look; double-click opens the file;
  "Show in Finder" and the inspector's path keep the physical location one step away, never in the way.

### Results component (S4 requirement)
S4 builds **one reusable results component**, used for every list of files the app shows: folder contents first, then tag
searches (S5–S6), filtered results and collections (S7). The grid, the list and the thumbnail system know nothing about
folders, tags or navigation; they display a result set and report selection and actions back.

```
ResultSource ──► ResultSet ──► ResultsController ──► Grid (NSCollectionView) / List (NSTableView)
(folder, All Files,   (ordered file ids,   (pages of row details,       ThumbnailService (by file id)
 untagged, tag query,  revision, count)     selection, scroll anchor)
 collection, any Query)
```

- **`ResultSource`** (CratesCore): a value describing what to show plus its sort, e.g. `.folder(location)`, `.allFiles`,
  `.untagged`, `.missing`, later `.query(Query)` and `.collection(id)`. S4 implements folder, All Files, Untagged and
  Missing & Offline; S5–S7 add cases without touching the views. A fixed list of file ids (`.files([Int64])`) is also a
  source, for selections and drag-and-drop.
- **`ResultSet`**: the full ordered list of matching `files.id` for one source, sort and index revision (250 k ids ≈ 2 MB,
  46 ms to compute, measured), with its count. It is computed off the main actor, cancelled when superseded, and replaced
  when the index revision changes (scan, tag edit).
- **Incremental loading:** row details (name, kind, size, dates, status, thumbnail key) are fetched by id in pages for the
  visible range plus a margin, and cached in a bounded LRU; scrolling fast never fetches more than the pages it passes. If
  computing the id list ever becomes the bottleneck (S11), the same interface can return the first page before the rest.
- **Identity by file id:** selection, the inspector subject, Quick Look and drag out work on file ids, so they survive
  re-sorting, live updates and switching between grid and list.
- **`ThumbnailService`** is keyed by file id plus size and modification time, not by path or folder, so the same thumbnail
  serves every view that shows the file, including offline ones.
- **Folders around the component, not in it:** the folder browser shows the path bar and subfolders, and feeds the folder's
  files to the results component as a `.folder` source. Opening a subfolder changes the source; the component doesn't know
  it happened.

### Revised roadmap (D10)
Approved; replaces the original S4–S11 in §3.2.

| # | Milestone | Scope | Done when |
|---|---|---|---|
| **S4** (implemented, in review) | Visual results | The reusable [results component](#results-component-s4-requirement): `ResultSource` (folder, All Files, Untagged, Missing & Offline; fixed id lists) → `ResultSet` of file ids → paged row loading; `NSCollectionView` grid; `NSTableView` list; `ThumbnailService` (Quick Look thumbnails, memory + disk cache); Quick Look on Space; inspector preview; drag out; sidebar restructured into Library and Locations, both opening the grid. Afterwards the legacy app is frozen (D3) | All Files at 250 k scrolls smoothly; offline files show cached thumbnails; the grid and list contain no folder- or tag-specific code |
| **S5** ✅ | Tags: management, hierarchy, assignment | `TagStore` + `TagGraph` (rules above, closure maintenance, cycle refusal, single parent); the D4 tag-name tests; sidebar tag tree with counts; selecting a tag shows its files (descendants included); Untagged; inspector token field (single and multiple selection); ⌘T bulk tagging; drag to tag and to move; Tag Manager (rename, merge, move, delete, colours, aliases); exact undo for every change | 10 000 files tagged in one action; a parent tag finds descendants' files; deleting then undoing any tag leaves every tag table unchanged; the legacy app still opens the library and shows the same tags |
| **S6** (implemented, in review; see [S6 notes](#s6-notes-2026-12-18) for what differs) | Tag search and filters | Full `Query` AST, compiler, text syntax parser; search tokens; All/Any/Exclude; kind, extension, location, status, size, date and name filters; live results (GRDB `ValueObservation`); query benchmarks in the test suite | The D11 targets hold at 250 k files |
| **S7** (implemented, in review; see [S7 notes](#s7-notes-2026-12-18)) | Collections and saved searches | Manual collections (ordered; flat, approved); saved searches stored by identity, never widening; sidebar Collections and Saved Searches sections | A search saved as a smart collection round-trips exactly |
| **S8** | Metadata and advanced filtering | Background metadata jobs (dimensions, duration, pages); rating and note; custom fields; rule-builder UI over the same AST; richer previews (PDFKit, AVKit, text) | Every filter in the rule builder is indexable and < 100 ms |
| **S9** | Duplicates and content identity | Background `quick_hash` / `full_hash`; duplicate finder (review only); hash-based relinking (cascade step 2), so tags follow files across drives | A file copied to another drive and deleted from the first keeps its tags after a rescan |
| **S10** | File operations | `FileOps`: rename, move, trash, all confirmed, journaled in `file_op_log`, undoable; root removal with a tag-loss warning; manual relink UI (Locate file / Locate root) | Every operation undoes cleanly; no operation without confirmation |
| **S11** | Live updates and performance | FSEvents with resume, mount monitor; `TagIndex` if S6 measurements on real libraries call for it; 1 M-file testing; memory budget | Changes made in Finder appear without a manual scan; 1 M files stay responsive |
| **S12** | Polish and distribution | Onboarding, accessibility audit, localisation readiness, notarised DMG; sandboxed build evaluated for the Mac App Store (security-scoped bookmarks, see S3 review notes) | A notarised build installs and runs on a clean Mac |
| Later | Interop and content | Content search (`fts_content`), XMP/JSON sidecars (needs `tags.uuid`), portable libraries, Spotlight and App Intents | |

Dependencies and grouping:
- **S4 before S5:** tagging needs something to select from. Tags in a folder table would be rebuilt when the grid arrives, so
  the result-set grid comes first, driven by a `ResultSource` so that S5's tag sources plug straight in.
- **Management, hierarchy and assignment together (S5):** the closure, the sidebar tree and assignment are tested against each
  other (a parent's results depend on all three); split, each half would ship without a way to verify it.
- **Search after tags (S6):** the AST and compiler are designed against real tag data; S5 already covers the single-tag
  search users need first.
- **Collections after search (S7):** a smart collection is a saved query.
- **Duplicates before file operations (S9 → S10):** hashing makes tags survive cross-drive moves, and the duplicate finder's
  "remove" action needs `FileOps`.
- **Live updates late (S11):** the app works with manual scans meanwhile; FSEvents changes no data model.

### Database, compatibility and recovery
- **No migration through S6** (D2): everything above fits the v2 schema. The legacy app keeps opening Crates libraries and
  sees Crates' tags (it reads the same tables).
- **When a migration comes** (v3: `tags.name_key`, `tags.uuid`, the `tag_edges(child_id)` index, anything S7+ needs): it is
  a new append-only script, `SchemaParityTests` is retired then, and the verified backup-before-migrating step (S2) protects
  the file. Crates keeps opening v1 and v2 libraries forever, upgrading them in place.
- **Tags are the most valuable data in a library**: files can be re-indexed by scanning, tags can't be recreated. No
  automatic process (scanning, relinking) ever removes an assignment: missing and offline files keep their tags.

#### Backup and undo policy
Approved 2026-12-14:
- Tag assignment/removal uses transactions and undo.
- Tag rename and merge use transactions and undo.
- Tag deletion requires confirmation and exact undo.
- Schema migrations require a verified backup.
- Do not make full database backups before every ordinary tagging action.

In practice: every tag change is one SQLite write transaction (all or nothing, so a crash never leaves half an edit) and
registers its exact inverse with the window's undo manager. The existing S2 machinery already makes a verified backup before
a migration and before Crates first writes to a legacy library; it stays as it is, and tag operations add no backups of their
own.

### Decisions (approved 2026-12-14)
| # | Decision | Outcome |
|---|---|---|
| D1 | Information architecture | **Approved:** Library / Tags / Collections / Locations sidebar; All Files grid as the default view; overview moved behind the library switcher |
| D2 | Schema | **Approved:** tags and search on the existing v2 schema with no migration; v3 (`name_key` unique index, `tags.uuid`, `tag_edges(child_id)` index) deferred |
| D3 | Legacy app | **Approved, amended:** frozen after S4 (no further changes) but **preserved** in `legacy/tauri/` on `main`; Crates libraries stay openable by it until a v3 migration is needed |
| D4 | Tag names | **Approved, subject to the [tag-name tests](#tag-name-tests-d4)** (normalisation and alias collisions): unique by name key (case- and width-insensitive, diacritic-sensitive) per disambiguation parent; aliases share the namespace |
| D5 | Hierarchy | **Single parent** for the first version, enforced by `TagStore` with no schema or data change; [implications](#single-parent-hierarchy-d5) |
| D6 | Search semantics | **Approved:** parent tags include descendants by default; several tags combine with AND by default; per-term Exclude; "exact tag" as an option |
| D7 | Deleting a tag | **Refined (clarified 2026-12-14):** confirmed and transactional; files lose only the deleted tag, which is never transferred; children move to its parent or become top-level, with their assignments intact; [exact undo](#deleting-a-tag-d7) of ids, relationships, assignments and dates |
| D8 | Implied tags | **Approved:** parents are implied by the hierarchy, never stored on files |
| D9 | Search engine | **Approved:** SQL first, as measured; in-memory `TagIndex` only if real libraries need it |
| D10 | Roadmap | **Approved with the revised order:** S4 visual results, S5 tags, S6 search, S7 collections, S8 metadata, S9 duplicates, S10 file operations, S11 live updates, S12 polish and distribution |
| D11 | Performance targets | **Approved as initial targets:** < 100 ms typical, < 250 ms broad ORs, < 16 ms inspector and autocomplete, at 250 k files |

### Open points
Settled in S5 as described in the [S5 notes](#s5-notes-2026-12-17): undo is per window and session-only; the rules are
enforced by the app.
- **Undo lasts for the session.** The undo manager is per window and in memory, so exact undo is available until the window
  or library closes, not after relaunch. A persistent "Recently Deleted Tags" would need a new table, so a migration (v3).
- **Rules are app-enforced until v3.** Name uniqueness and a single parent have no database constraint while the legacy app
  must open libraries. A database edited by hand or by another tool can break them; Crates reads such data without changing
  it (see D4 and D5), but cannot prevent it.
- **Saved searches that name a deleted tag (S7).** A smart collection holds tag ids; when the tag is deleted the term must
  become "missing tag" in the UI and return to normal on undo.
- **Cross-drive moves lose tags until S9.** Without content hashes, a file moved to another drive becomes a new row; the old
  row is kept as missing with its tags, so nothing is lost, but the tags don't follow the file until hash relinking.
- **Targets come from synthetic data (D11).** The measurements use a generated library; tag distributions in real use may
  differ, which is what S6's in-suite benchmarks and S11's 1 M-file tests check.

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
