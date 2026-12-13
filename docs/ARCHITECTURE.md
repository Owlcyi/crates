# Universal File Library: Research & Architecture

Status: v0.2, decisions recorded (2026-12-13) · Stack: Tauri 2 · React · TypeScript · Tailwind · Rust · SQLite

---

## Part 1: What TagStudio does (research notes)

Source studied: `TagStudioDev/TagStudio` @ `9b155ca` (Dec 2026). Python + PySide6 (Qt) + SQLAlchemy on SQLite.

**Licensing note:** the repo is GPL-3.0 overall, but files carry per-file SPDX headers and some core modules
(sync, scanners, ignore, tag cache, file renderer) are marked MIT. We still copy **no code from either**.
Everything below is a description of behaviour, and our design is written from scratch in Rust/TS.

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

## Part 2: Our architecture

### 2.1 Guiding principles
1. **Originals are sacred.** The core opens user files read-only. Only the `file_ops` module can mutate the filesystem.
   Every mutation is an explicit, user-confirmed `FileOperation` (rename, move, trash), logged and undoable.
   Deletion always goes to the Trash.
2. **Local-first, single file of truth.** One SQLite DB per library, WAL mode. No network.
3. **Rust owns the data; React owns pixels.** All indexing, querying and thumbnailing happen in Rust. The UI asks for
   pages of IDs and small DTOs, never whole tables.
4. **One query engine.** Search bar, filter UI and smart collections all compile to the same `Query` AST, which compiles to SQL.

### 2.2 Process and module layout

```
file-library/
├─ crates/
│  ├─ core/              # pure Rust lib, no Tauri dependency (unit-testable, CLI-able)
│  │  ├─ db/             # rusqlite pool, migrations, repositories
│  │  ├─ model/          # File, Root, Tag, FieldDef, Collection, Query AST
│  │  ├─ indexer/        # walker, reconciler, identity, relink, watcher
│  │  ├─ query/          # parser (text → AST), compiler (AST → SQL), rule JSON (de)serialise
│  │  ├─ extract/        # metadata (EXIF, media duration, dims) + text extraction for FTS
│  │  ├─ thumbs/         # job queue, generators, disk cache, eviction
│  │  ├─ volumes/        # macOS volume UUIDs, mount/unmount events, bookmarks
│  │  └─ file_ops/       # the ONLY module with write access to user files
│  └─ cli/               # optional: `flib scan`, `flib query` for debugging/benchmarks
├─ src-tauri/            # thin shell: commands, events, custom URI protocols, menus, capabilities
└─ src/                  # React + TS + Tailwind
```

Threading: one **writer thread** owns the write connection (commands are sent over a channel, so there are no lock fights);
a **read pool** (r2d2, 4–8 connections) serves queries; **rayon** handles the walk, hashing and thumbnails;
**tokio** runs async Tauri commands.

### 2.3 Where data lives
```
~/Library/Application Support/<App>/
  app.db                         # list of libraries, prefs
  libraries/<library-uuid>/
    library.db                   # all metadata (+ FTS5 tables)
    thumbs/ab/cd/<key>.webp      # sharded thumbnail cache
    backups/library-YYYYMMDD.db  # rolling auto-backups via SQLite online backup API
```
A library has **N roots** (folders, possibly on different volumes). Optional later: "portable library" mode that stores
`library.db` on the external drive itself so it travels with the drive.

### 2.4 Schema (initial)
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
- Contentless FTS5 tables are keyed by `files.id` (rowid) and kept in sync by the writer thread.
  The **trigram** tokenizer gives fast substring search on names and paths, which TagStudio does with table scans.

### 2.5 Indexing pipeline
```
 walk (ignore crate, parallel)  ─►  stat + identity  ─►  reconcile  ─►  writer thread (batched txns)
                                                            │
                                     enqueue: metadata extract ▸ quick_hash ▸ thumbs ▸ FTS text
```
1. **Walk** with the `ignore` crate's parallel walker (gitignore semantics, global ignore list, symlink-cycle safe).
   It is in-process, so we don't need a ripgrep subprocess.
2. **Stat**: size, mtime, birthtime, inode/file id, UTI.
3. **Reconcile** against `(root_id, rel_path)`: unchanged entries are skipped; changed ones get stats updated and dependents re-queued
   (thumb, text); new ones go to the relink candidates; unseen ones are marked missing (or **offline** if the volume is unmounted).
4. **Background jobs** run in priority order: items visible in the grid first, then the rest. They are resumable and cancellable,
   and progress is streamed to the UI over a Tauri `Channel`.
5. **Live updates**: the `notify` crate (FSEvents backend) is debounced (~500 ms) and turns events into targeted re-stat/reconcile
   of the affected paths. A full reconcile runs on app launch and on volume mount.

### 2.6 File identity and relinking (requirement 12)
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
- Volume mount/unmount comes from `DiskArbitration` (or `NSWorkspace` notifications), which triggers a reconcile.
- **Manual relink UI**: "Locate root…" re-points a whole root, so every file follows with one action. "Locate file…" handles a single file,
  then offers to apply the same path change to its siblings.

### 2.7 Search and smart collections
**Query AST** (Rust enum, serialised to JSON for smart collections and shared with TS via generated types):
```
Query = And[Query] | Or[Query] | Not(Query) | Pred
Pred  = Tag{id, include_descendants} | Untagged
      | Text{scope: name|path|content|fields|all, value}
      | Kind{group} | Ext{set} | Size{op, n} | Date{field: added|modified|created, op, value | relative}
      | Field{field_id, op, value} | Rating{op, n} | Dims{…} | Duration{…}
      | InCollection{id} | Status{ok|missing|offline} | Root{id}
```
- **Text syntax** (our own grammar, parsed with a small `winnow`/hand-rolled parser):
  `cat #animals -#archived kind:image size>2mb added:<30d rating>=4 "exact phrase" field:client=acme (a OR b)`.
  The UI highlights tokens and shows autocomplete for tags, fields and kinds.
- **Rule builder UI** (Eagle/Finder-style "match all/any of" rows) edits the *same AST*, so a search can be saved as a smart collection in one click.
  Relative dates (`last 30 days`) are stored symbolically and evaluated at query time.
- **Compiler**: AST → parameterised SQL (never string-concatenated values). Tag-all-of uses an intersect or `HAVING COUNT`
  over the closure join. Text predicates go to `fts_names MATCH ?` / `fts_content MATCH ?`. Ranking is bm25 when there's a text term,
  otherwise the chosen sort.
- **Paging**: keyset pagination (`WHERE (sort_key, id) > (?, ?)`) for smooth infinite scroll. The total count is computed separately
  and lazily.
- **Instant search**: debounce 80 ms. Stale queries are cancelled through `sqlite3_interrupt` / the progress handler.
- Tag autocomplete is served from an in-memory `TagIndex` (names, aliases, closure) held in Rust and rebuilt on tag edits.
  It is like TagStudio's tag cache, but ours.

Performance target: < 50 ms for typical queries on 250k files on an M-series Mac. Benchmarks live in `crates/cli`.

### 2.8 Thumbnails and previews
**Generators** (first that succeeds wins):
1. **QuickLook Thumbnailing** (`QLThumbnailGenerator` via `objc2` bindings): images incl. HEIC/RAW, PDF, video,
   Office/iWork, fonts, USDZ, and any third-party app that ships a QL extension. This one choice gives broad format coverage on macOS.
2. `image` crate (+ `fast_image_resize`) for common rasters when QL is slow or unavailable.
3. Optional `ffmpeg` sidecar for video frames that QL can't decode.
4. Fallback: a type icon (`NSWorkspace.icon(forFile:)`) rendered at size.

**Cache**: `key = blake3(file_id, size, mtime, size_class, generator_version)`. The file is stored at
`thumbs/ab/cd/<key>.webp` in 2 size classes (≈320 px for the grid, ≈1280 px for the inspector). The DB `thumbs` table tracks bytes and `last_used`
for **per-file LRU eviction** under a user budget (default 2 GB). Failures are recorded with the generator version, so an
upgrade retries them.

**Delivery to the webview**: a custom URI scheme `thumb://<file_id>/<size>` registered with
`register_asynchronous_uri_scheme_protocol`. The webview loads `<img src>` directly, so there's no base64 over IPC and the
browser caches it. A miss returns a placeholder and fires a `thumb-ready` event when the job finishes.

**Previews** (inspector and full-screen):
| Kind | Renderer |
|---|---|
| Image (incl. HEIC/RAW via QL-generated large preview) | `<img>`, zoom/pan |
| Video / audio | HTML5 `<video>`/`<audio>` via a scoped read-only `media://` protocol with HTTP Range support |
| PDF | pdf.js |
| Text / code / Markdown | Rust reads the first N KB → Shiki highlighting / Markdown render |
| Fonts | `@font-face` sample sheet |
| Everything else | **Space bar → native QuickLook panel** (`QLPreviewPanel`), like Finder |

### 2.9 Frontend
- **State**: TanStack Query for server-ish data (pages, file details, tags). Zustand for UI state (selection, view mode,
  sidebar, active query).
- **Grid**: TanStack Virtual. Modes are uniform grid, justified rows (Eagle-style, uses stored width/height), and list/table
  with sortable columns. Zoom slider. Supports 100k+ items.
- **Layout**: sidebar (Library roots · Collections · Smart collections · Tag tree with colours/drag-to-nest) · grid ·
  inspector (preview, tags with category grouping, fields, file info, relink status).
- **Interaction**: multi-select (click/⇧/⌘, marquee), drag files onto tags or collections to tag them, ⌘K command palette (`cmdk`),
  quick tag-entry popover (`T`), keyboard-first navigation.
- **UI kit**: Radix primitives + Tailwind, macOS-native feel (vibrancy via `window-vibrancy`, system accent colour, SF font).
- **Typed IPC**: `tauri-specta` generates TS types and command bindings from Rust signatures, so there's a single source of truth.

### 2.10 Safety model (requirement 10)
- Tauri **capabilities**: the webview gets no `fs` plugin write permissions at all, and media protocols are read-only and
  restricted to library roots.
- In `core`, user files are only ever opened with `File::open` (read). The `file_ops` module is the single exception, and its API
  takes a `ConfirmedOp` token that can only be built by the confirmation-dialog command flow.
- Operations: rename, move, trash (`NSFileManager.trashItem`, never `unlink`), reveal in Finder, open with default app.
  Each op is journaled in `file_op_log` with its inverse for undo.
- The DB is never written into user folders unless "portable library" mode is explicitly enabled.
- Auto-backup `library.db` daily and before every migration.

### 2.11 Key crates and packages (all permissive licences)
Rust: `tauri 2`, `rusqlite` (bundled, `fts5`), `r2d2_sqlite`, `rusqlite_migration`, `ignore`, `notify`, `rayon`, `tokio`,
`blake3`, `image`, `fast_image_resize`, `webp`, `kamadak-exif`, `objc2` + `objc2-quick-look-thumbnailing`/`objc2-app-kit`,
`serde`, `specta`/`tauri-specta`, `thiserror`, `tracing`.
TS: `react`, `typescript`, `tailwindcss`, `@tanstack/react-query`, `@tanstack/react-virtual`, `zustand`, `@radix-ui/*`,
`cmdk`, `pdfjs-dist`, `shiki`.

---

## Part 3: Delivery plan

| Milestone | Scope | Done when |
|---|---|---|
| **M0 Skeleton** | Tauri 2 + React/TS/Tailwind scaffold, cargo workspace (`core`, `cli`), specta bindings, migrations, CI (fmt, clippy, tests) | App opens and lists libraries |
| **M1 Index** ✅ | Roots, volumes, walker, reconcile, batched writer, progress channel | 100k-file folder indexed with live progress, rescan is incremental. *Measured: 1.2 s first scan, 0.13 s rescan, 4–16 ms page queries* |
| **M2 Grid** ✅ | `thumb://` protocol, QL thumbnails, cache + eviction, virtualised grid & list, inspector basic info | Smooth 60 fps scroll on 100k items |
| **M3 Tags** | Tag CRUD, colours, aliases, nesting (DAG + closure), tag tree sidebar, bulk tagging, drag-to-tag | Search by parent tag returns descendants' files |
| **M4 Search** | AST, text parser, SQL compiler, FTS5 names, keyset paging, sort modes | < 50 ms on 250k-file benchmark |
| **M5 Metadata & collections** | Field defs/values UI, manual + smart collections, rule builder | Saved search ↔ smart collection round-trips |
| **M6 Previews** | Inspector previews per kind, space-bar QuickLook, media protocol w/ Range | All requirement-1 types preview or fall back to QL |
| **M7 Robustness** | FSEvents watcher, relink cascade, offline drives, relink UI, backups, `file_ops` + undo | Unplug/replug drive keeps all tags; moved files relink automatically |
| **M8 Content search** | Text extraction (plain/code/Markdown/PDF/Office), `fts_content`, duplicate finder | Find a PDF by a sentence inside it |

| **M9 Interop** | Sidecar export (below), optional "Import (copy) into folder…" with explicit consent, portable libraries | Tags round-trip into Lightroom/Bridge via XMP |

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

## UI direction: current Apple Human Interface Guidelines
- **Native window chrome**: overlay title bar with inset traffic lights, unified toolbar, system **sidebar material**
  (real NSVisualEffectView vibrancy via Tauri `windowEffects`), and glass-style floating controls (capsule search field,
  segmented view switcher).
- **Three-pane layout** like Finder/Photos: source-list sidebar · content · inspector (toggle ⌥⌘I).
- **System typography and colour**: SF Pro via `-apple-system`, semantic label/fill/separator colours, follows the
  system accent colour and Light/Dark appearance automatically. Tag colours use Apple's system palette
  (red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray).
- **Motion and density**: 13 px body text, 28 px sidebar rows, 8–12 px continuous corner radii, subtle spring transitions,
  honours Reduce Motion / Reduce Transparency.
- **Keyboard-first**: ⌘F search, Space QuickLook, ⌘1/⌘2 grid/list, ⌘+/⌘− zoom, ⌘K command palette.
