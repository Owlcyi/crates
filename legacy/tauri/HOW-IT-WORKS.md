# Library: How It Works

> Version 0.1 · December 2026 · Covers milestones M0–M2 (libraries, folder indexing, thumbnails)
>
> **Legacy:** this documents the Tauri implementation, kept in `legacy/tauri/` as the reference for the native
> Swift migration. Paths below are relative to `legacy/tauri/`. Current architecture: [../../docs/ARCHITECTURE.md](../../docs/ARCHITECTURE.md).

This document has two parts:

- **Part 1: User Guide.** What the app does and how to use it. No technical knowledge needed.
- **Part 2: Developer Guide.** How the app is built, for programmers working on the code.

---

# Part 1: User Guide

## 1. What is Library?

Library is a Mac app that organises **every kind of file** you own (photos, videos, PDFs, documents, music, fonts, design files and more) in one fast, visual place.

Think of it as a **catalogue** for your files. A real library's catalogue tells you what every book is and where it sits, but it never moves the books. In the same way, Library looks at your folders, builds a catalogue of what's inside, and lets you browse and search it, while your files stay exactly where they are.

## 2. Our promises

| Promise | What it means for you |
|---|---|
| **Your files are never moved or changed** | Library only *reads* your folders. It doesn't rename, move, edit or delete anything on your disk. |
| **Everything stays on your Mac** | No accounts, no cloud, no internet connection. Your catalogue is stored locally. |
| **Nothing is lost when files move** | If you rename or move a file, Library recognises it and keeps its information. |
| **Unplugged drives are fine** | Files on an external drive stay in your catalogue while the drive is disconnected. |

## 3. Getting started

### Step 1: Create a library
When you open the app, the **Welcome** window appears. Click **New Library…**, give it a name (for example *Photos* or *University*), and press **Create**.

You can have several libraries, such as one for work and one for personal files. They appear in the Welcome window, most recently used first.

### Step 2: Add folders
In the sidebar, click **+** next to **Locations** (or the **Add Folder…** button in an empty library), then choose one or more folders.

Library immediately starts **indexing**: it goes through the folder and everything inside it, noting each file's name, size and dates. A counter shows progress ("Indexing… 12,345 found"), and files appear in the window as they're found. A folder of 100,000 files takes only a second or two.

> **Tip:** You can add folders from different places, including external drives. You can't add the same folder twice, or a folder that's inside one you've already added (it's already included).

### Step 3: Browse
That's it. Your files are now in the catalogue.

## 4. The window at a glance

```
┌──────────────┬──────────────────────────────────────────┬──────────────┐
│ SIDEBAR      │  TOOLBAR  title · count   [size][▦ ☰][⇅][search][▣]│ INSPECTOR    │
│              ├──────────────────────────────────────────┤              │
│ Library      │                                          │  preview     │
│ Locations    │          your files                      │  name, size  │
│ Kinds        │          (grid or list)                  │  tags        │
│              │                                          │  rating      │
│ [Library ▾]  │                                          │  information │
└──────────────┴──────────────────────────────────────────┴──────────────┘
```

### The sidebar (left)

| Section | What it shows |
|---|---|
| **All Items** | Every file in the library. |
| **Recently Added** | Files added to the library in the last 30 days. |
| **Untagged** | Files without any tags (tagging arrives in the next update). |
| **Missing & Offline** | Files that can't currently be found (see section 7). Only shown when there are some. |
| **Locations** | The folders you added, each with its file count. A drive icon means an external drive; a cloud-with-a-slash icon means it's disconnected. A spinning indicator means it's being scanned. |
| **Kinds** | Quick filters for Images, Movies, PDFs, Documents and Audio. |
| **Library switcher** (bottom) | Shows the current library. Click it to return to the Welcome window and switch libraries. |

**Folder options:** hover over a folder in *Locations* and click **⋯**:
- **Rescan** checks the folder again for changes.
- **Stop Scanning** stops a scan that's running (nothing is lost).
- **Remove from Library…** takes the folder out of your catalogue. You'll be asked to confirm. **Files on your disk are not affected.**

### The toolbar (top)
- **Title and count:** the current view and how many items it contains.
- **Size slider:** makes thumbnails bigger or smaller (grid view only).
- **Grid / List switch:** large thumbnails, or a detailed table.
- **Sort menu (⇅):** sort by Name, Kind, Date Modified, Date Added or Size. Choose the same option again to reverse the order.
- **Search field:** type part of a file's name or folder path. Results update as you type.
- **Inspector button:** shows or hides the right-hand panel.

### The file area (middle)
- **Grid view** shows a thumbnail of every file, like Finder's icon view.
- **List view** shows a table with Name, Date Modified, Size, Kind and Tags. Click a column header to sort by it.

**Selecting files** works like Finder:
- **Click** selects one file.
- **⌘-click** adds or removes a file from the selection.
- **⇧-click** selects a range.
- **Click empty space** or press **Esc** to deselect.

### The inspector (right)
Shows details of what's selected:
- **One file:** a large preview, its name, kind and size, tags, rating, and information (dates modified and added, image dimensions, and the folder it's in).
- **Several files:** a stacked preview with the number of items and their total size.
- **Nothing selected:** "No Selection".

## 5. Thumbnails

Library shows a real preview for almost every file, using the same engine as Finder and Quick Look:

- Photos, including iPhone HEIC and camera RAW
- A frame from videos
- The first page of PDFs, Word, Pages, Keynote and Excel files
- A sample of fonts ("Aa")
- Text and code files
- App icons, and the normal Mac icon for anything else

Each thumbnail is made once and saved, so it appears instantly next time. When you scroll quickly, the items in front of you are drawn first. If a file is edited, its thumbnail updates automatically.

Saved thumbnails use up to 2 GB of space. When that fills up, the ones you haven't looked at for the longest are removed and simply re-created if needed.

## 6. Searching

Type in the search field at the top right (or press **⌘F**).

- It matches anywhere in a file's **name or folder path**. For example, `holiday` finds *Summer Holiday.jpg* and everything inside a folder called *Holidays*.
- Several words narrow the results: `report 2025` finds files matching **both**.
- A short word like `pdf` or `mp3` also matches files of that type.
- Press **Esc** in the search field to clear it.

Searching combines with the sidebar. Choose *PDFs*, then type `invoice`, to search only PDFs.

## 7. When files move, disappear, or live on external drives

| What happened | What Library does |
|---|---|
| You **renamed** a file | It's recognised on the next scan. Its information is kept. |
| You **moved** a file to another folder inside the same location | Recognised and kept. |
| You **edited** a file | Its size, date and thumbnail are updated. |
| You **deleted** a file | It's marked **Missing** (greyed out with a broken-link badge). Its information is kept in case it comes back. |
| A missing file **reappears** | It returns to normal automatically. |
| You **unplugged an external drive** | Its files are marked **Offline**. They stay in the catalogue with their thumbnails, and come back when you reconnect the drive. Library recognises the drive itself, even if macOS gives it a slightly different name. |

Library rescans your folders automatically every time you open a library. You can also rescan a folder from its **⋯** menu.

> **Automatically ignored:** hidden files and system clutter (such as `.DS_Store`) are skipped. App bundles and documents that macOS stores as folders (such as `.app`, Keynote files or a Photos library) are treated as **one** item, not thousands of internal files.

## 8. Keyboard shortcuts

| Shortcut | Action |
|---|---|
| **⌘F** | Search |
| **⌘1** / **⌘2** | Grid view / List view |
| **⌘+** / **⌘−** | Bigger / smaller thumbnails |
| **⌘A** | Select all (items loaded so far) |
| **⌥⌘I** | Show / hide inspector |
| **Esc** | Deselect, or clear the search field |

## 9. Appearance and accessibility

Library follows macOS:
- **Light and Dark mode** switch automatically.
- Buttons and selections use **your accent colour** from System Settings.
- The sidebar uses the translucent macOS sidebar style.
- **Reduce Motion** and **Reduce Transparency** settings are respected.

## 10. Where your information is stored

Everything Library knows is saved in:

```
~/Library/Application Support/dev.filelibrary.desktop/
```

This holds your list of libraries, each library's catalogue, and its saved thumbnails. **Nothing is ever written into your own folders.**

## 11. Coming soon

| Update | Feature |
|---|---|
| **Tags** | Coloured, nestable tags (e.g. *Travel → Japan*). Tag files by dragging them onto a tag. |
| **Advanced search** | Search by tag, type, size, date or rating, and combine conditions. |
| **Custom fields and smart collections** | Your own fields (e.g. *Client*, *Due date*) and collections that fill themselves based on rules. |
| **Previews** | View photos, play videos and read PDFs inside the app; press Space for Quick Look. |
| **Live updates** | Changes in Finder show up instantly, plus Undo. |
| **Search inside files** | Find a PDF or document by a sentence it contains. |
| **Tag export** | Save tags as `.xmp`/`.json` files that apps like Lightroom can read. |

## 12. Frequently asked questions

**Does Library copy my files?** No. It only stores information *about* them. A library of 100,000 files uses a few dozen megabytes plus thumbnails.

**What happens if I delete a library or remove a folder?** Only the catalogue information is removed. Your files are untouched.

**Can I use it with files on a USB drive or NAS?** Yes. Add the folder like any other. When the drive is disconnected, its files show as Offline.

**Why does a file show a generic icon instead of a preview?** macOS has no preview for that file type, so the app shows the same icon Finder would.

---

# Part 2: Developer Guide

## 1. Overview

Library is a local-first desktop app built with **Tauri 2**:

| Layer | Technology | Responsibility |
|---|---|---|
| UI | React 19, TypeScript, Tailwind CSS 4, Zustand, TanStack Virtual, lucide-react | Rendering, interaction, view state |
| Bridge | Tauri 2 (IPC commands, channels, custom URI scheme, dialog plugin) | Typed calls between webview and Rust |
| Core | Rust (`flib-core`), rusqlite (bundled SQLite + FTS5), `ignore`, `blake3`, `imagesize`, objc2 (QuickLook/AppKit) | Storage, indexing, querying, thumbnails |
| Storage | SQLite in WAL mode, one DB per library + an app registry | Source of truth for all metadata |

**Design principles:**
1. **Originals are sacred.** The core opens user files read-only (directory reads, `lstat`, QuickLook reads). Nothing writes inside user folders.
2. **Rust owns data, React owns pixels.** The UI requests pages of small DTOs, never whole tables.
3. **Testable core.** `flib-core` has no Tauri dependency, so it is unit-tested and benchmarked from a CLI.
4. **One source of truth per concern.** Schema in `db/schema.rs`; IPC types mirrored in `src/lib/types.ts`.

The design rationale and the TagStudio research are in [ARCHITECTURE.md](../../docs/ARCHITECTURE.md).

## 2. Repository layout

```
legacy/tauri/
├─ Cargo.toml                 Cargo workspace (core, cli, src-tauri)
├─ package.json               Frontend + Tauri CLI scripts
├─ vite.config.ts             Vite (port 1420, ignores Rust dirs)
├─ index.html
├─ HOW-IT-WORKS.md            This document
│                             (icon source: ../../Resources/AppIcon.svg; architecture: ../../docs/ARCHITECTURE.md)
├─ crates/
│  ├─ core/src/
│  │  ├─ lib.rs               Module root, `now_ms()`
│  │  ├─ error.rs             `Error` enum (serialises to string for IPC)
│  │  ├─ model.rs             Serde DTOs shared with the UI
│  │  ├─ db/mod.rs            Connection setup + migration runner
│  │  ├─ db/schema.rs         APP_MIGRATIONS, LIBRARY_MIGRATIONS
│  │  ├─ store.rs             AppStore: library registry (app.db)
│  │  ├─ library.rs           Library: roots, stats, paged queries
│  │  ├─ scan.rs              Scanner: walk, diff, relink, save
│  │  ├─ volumes.rs           Volume UUIDs, root resolution
│  │  ├─ kinds.rs             Extension → kind, macOS packages
│  │  └─ thumbs/
│  │     ├─ mod.rs            Thumbs: cache, keys, eviction
│  │     ├─ quicklook.rs      QLThumbnailGenerator + encode (macOS)
│  │     └─ pool.rs           Bounded LIFO worker pool
│  └─ cli/src/main.rs         `flib bench-scan` / `flib bench-thumbs`
├─ src-tauri/
│  ├─ tauri.conf.json         Window, CSP, bundle
│  ├─ capabilities/default.json  Webview permissions
│  └─ src/
│     ├─ lib.rs               Builder: plugins, protocol, commands
│     ├─ commands.rs          AppState + IPC commands
│     └─ thumb_protocol.rs    `thumb://` handler
└─ src/
   ├─ main.tsx, App.tsx       Entry, layout, empty states, shortcuts
   ├─ index.css               Design tokens (Apple semantic colours)
   ├─ store.ts                Zustand store: library, stats, scans, UI state
   ├─ lib/
   │  ├─ api.ts               IPC wrappers, demo fallback, row → item
   │  ├─ useFiles.ts          FileWindow: paged native data / demo data
   │  ├─ types.ts             TS mirrors of Rust models
   │  ├─ demo.ts              Deterministic demo dataset
   │  └─ format.ts            Bytes/dates/durations, kind labels
   └─ components/
      ├─ Welcome.tsx          Library picker / creator
      ├─ Sidebar.tsx          Sources, Locations (roots), Kinds, Tags
      ├─ Toolbar.tsx          Title, zoom, view switch, sort, search
      ├─ Grid.tsx             Virtualised thumbnail grid
      ├─ ListView.tsx         Virtualised table
      ├─ Inspector.tsx        Selection details
      ├─ Thumb.tsx            Thumbnail (real via thumb://, or placeholder)
      └─ useElementWidth.ts   ResizeObserver hook
```

## 3. Runtime architecture

```
┌──────────────────────── WebView (React) ────────────────────────┐
│ store.ts ── native.*() ──► invoke("cmd")       <img src="thumb://…">│
└───────────────┬──────────────────────────────────────┬──────────┘
                │ IPC (JSON) + Channel<ScanProgress>   │ custom URI scheme
┌───────────────▼──────────────────────────────────────▼──────────┐
│ src-tauri: commands.rs (spawn_blocking)    thumb_protocol.rs     │
│            AppState { AppStore, Library cache, Thumbs cache,     │
│                       scan cancel flags, thumb_io, thumb_render } │
└───────────────┬──────────────────────────────────────┬──────────┘
                │                                      │
┌───────────────▼──────────── flib-core ───────────────▼──────────┐
│ AppStore  Library  scan  volumes  thumbs(+quicklook, pool)       │
└───────────────┬──────────────────────────────────────────────────┘
                ▼
     app.db · libraries/<uuid>/library.db · libraries/<uuid>/thumbs/
```

**Threading:**
- All IPC commands are `async` and run their SQLite work in `tauri::async_runtime::spawn_blocking`, so the main thread never blocks.
- Each `Library` method opens its own connection. WAL mode lets reads (queries, stats, thumbnail lookups) run while a scan writes.
- The scanner walks in parallel (`ignore::WalkParallel`) and feeds a bounded `mpsc::sync_channel(8192)`. A single consumer diffs against the DB and writes in batched transactions.
- Thumbnails use two pools: `thumb-io` (4 workers) for cache lookups, and `thumb-render` (CPU/2, clamped to 2–6 workers, LIFO, capacity 240) for QuickLook renders.

## 4. On-disk layout

```
~/Library/Application Support/dev.filelibrary.desktop/
├─ app.db                         registry (libraries, prefs)
└─ libraries/<library-uuid>/
   ├─ library.db (+ -wal, -shm)   all metadata for one library
   └─ thumbs/ab/cd/<key>.{jpg,png} thumbnail cache
```

Library ids are UUIDs and are validated before being joined into paths (`AppStore::library_dir`), so an id can't escape the data directory.

## 5. Database

### 5.1 Connection and migrations
`db::open` sets `journal_mode=WAL`, `synchronous=NORMAL`, `foreign_keys=ON`, `busy_timeout=5000` and `temp_store=MEMORY`.

`db::migrate` applies an ordered list of SQL strings using `PRAGMA user_version`, one transaction per migration. It refuses databases newer than the app (`Error::SchemaTooNew`).

**Rule:** migrations are append-only. Never edit one that has shipped; add a new entry instead.

| Version | Contents |
|---|---|
| Library v1 | Full initial schema (below) |
| Library v2 | `roots.last_scanned_at`; indexes on `files(status)`, `files(name COLLATE NOCASE, id)`, `files(size, id)` |
| App v1 | `libraries`, `prefs` |

### 5.2 Library schema (summary)

| Table | Purpose | Notes |
|---|---|---|
| `volumes` | One row per volume | `uuid` (APFS/HFS UUID or fingerprint), `last_mount_path`, `is_removable` |
| `roots` | Folders added by the user | `volume_id` + `rel_path` relative to the mount; `status` online/offline/missing; `bookmark` reserved for sandboxing |
| `files` | One row per file | `UNIQUE(root_id, rel_path)`; `size`, `mtime`, `btime` (ms), `fs_file_id` (inode), `kind`, `status` ok/missing/offline/ignored, `width`/`height` |
| `tags`, `tag_aliases`, `tag_edges`, `tag_closure`, `file_tags` | Tag DAG with a precomputed closure | Used from M3; `list_files` already supports `Source::Tag` via the closure |
| `field_defs`, `field_values` | Typed custom fields | Used from M5 |
| `collections`, `collection_items` | Manual and smart collections | Used from M5 |
| `fts_names` | FTS5, **trigram**, contentless (`contentless_delete=1`) | `rowid = files.id`; columns `name`, `rel_path` |
| `fts_content` | FTS5, unicode61 | Extracted text, used from M8 |
| `thumbs` | Thumbnail cache index | `(file_id, size_class)` → `cache_key`, `bytes`, `last_used`, `state` ready/failed, `generator` |
| `sidecar_settings` | XMP/JSON export settings per root | Used from M9 |
| `file_op_log` | Journal of user-confirmed file operations | Used from M7 |
| `meta` | Key/value (library id, created_at) | |

## 6. Core modules

### 6.1 `AppStore` (`store.rs`)
The registry of libraries in `app.db`.
- `create_library(name)` validates the name (trimmed, 1–120 characters), creates `libraries/<uuid>/`, migrates `library.db`, then inserts the registry row. On any failure it removes the folder it just created.
- `open_library(id)` migrates the library to the current schema and stamps `last_opened_at`.
- `list_libraries()` sorts by most recently used and includes file and tag counts (read-only connections).

### 6.2 Volumes (`volumes.rs`)
- `volume_for(path)` calls `statfs` to get the mount point, then `getattrlist(ATTR_VOL_UUID)` for the volume UUID. If there is no UUID, it falls back to a `mount path + capacity` fingerprint.
- **Firmlinks:** `/Users/...` sits on the Data volume (`/System/Volumes/Data`) but appears under `/`. When a path doesn't start with the real mount point, `/` is used as the prefix.
- `resolve(uuid, last_mount, rel)` tries the last mount point, then `/`, then every `/Volumes/*`. It accepts a candidate only if its UUID matches. This is how a drive remounted as `/Volumes/Photos 1` is still found.

### 6.3 Roots (`Library::add_roots` / `remove_root`)
- **Adding** canonicalises the path, requires a directory, upserts the volume, and rejects duplicates and nested or parent overlaps on the same volume.
- **Removing** deletes DB rows (files cascade), clears the FTS rows explicitly (FTS has no foreign keys), then deletes that root's cached thumbnail images. User files are never touched.

### 6.4 Scanner (`scan.rs`)

```
resolve root ─► offline? ─► mark root + files offline, stop
     │
snapshot DB (rel_path → id,size,mtime,inode,status)
     │
parallel walk ──channel──► consumer: seen? changed? → batch UPDATE
     │                                 new?          → new_files[]
cancelled? ─► stop (nothing marked missing)
     │
relink unseen ↔ new_files (3 passes, unique 1:1 only)
     │
INSERT remaining new (2,000/txn) + fts_names
     │
mark remaining unseen 'missing', stamp last_scanned_at
```

**Walk rules:**
- Hidden entries and known junk (`.DS_Store`, `Thumbs.db`, …) are skipped.
- Symlinks are not followed, and the walk never crosses into another file system.
- Directories with package extensions (`.app`, `.key`, `.photoslibrary`, …) are emitted as **one** file and not descended into.
- Paths that aren't valid UTF-8 are counted as errors.

**Change detection:** a file is rewritten only if size, mtime, inode or status differ. An unchanged rescan therefore does no writes.

**Relinking** (`plan_relinks`). Each pass accepts a key only when it occurs exactly once on each side:
1. **Inode:** same `fs_file_id`, plus the same name *or* size (this guards against inode reuse).
2. **Name + size + mtime:** moved, untouched.
3. **Size + mtime:** renamed, untouched, and only for files of 4 KiB or more.

A relink rewrites the existing row (keeping its `id`, so tags and fields follow) and its FTS entry.

**Progress:** a `ScanProgress { phase, scanned, added, updated, relinked, missing, errors, elapsed_ms }` is emitted at most every 120 ms and at each phase change. The phases are `walking`, `saving`, `done`, `offline` and `cancelled`.

**Cancellation:** an `AtomicBool` is checked in the walker and after the walk. A cancelled scan never marks files missing.

### 6.5 Queries (`Library::list_files`, `stats`)
- `FileQuery { source, text, sort, ascending, offset, limit }` → `FilePage { total, offset, items }`. `limit` is clamped to 1–2,000.
- **Sources:** `all`, `recent` (added in the last 30 days), `untagged`, `missing` (missing or offline), `kind`, `root`, `tag` (via `tag_closure`) and `collection`. Ignored files are always excluded.
- **Text:** each whitespace-separated term (up to 16) is ANDed. Terms of 3+ characters use `fts_names MATCH '"term"'` (trigram substring on name and path). Shorter terms use `name LIKE %term%` (escaped) or `ext = term`.
- **Sorting** always ends with `id` as a tiebreak, so paging is stable.
- **Paths** in results are absolute, built from `volumes.last_mount_path + roots.rel_path + files.rel_path`.
- `stats()` returns the total, untagged and missing counts, counts per kind, and roots with per-root file counts.

> Planned for M4: a query AST shared by the search bar, filter UI and smart collections; keyset pagination; bm25 ranking.

### 6.6 Thumbnails (`thumbs/`)

**Cache key:** `blake3(file_id, size, mtime, size_class, GENERATOR_VERSION)`, truncated to 32 hex characters. Images are stored at `thumbs/ab/cd/<key>.jpg|png`.
- An edit changes the key, so the thumbnail regenerates.
- Offline files keep their key, so the cached image is still served.

**Size classes:** `Grid` = 512 px, `Large` = 1280 px (longest side). The UI picks `Large` when `box × devicePixelRatio > 512`.

**Lookup (fast path):**
1. One SQL join: file + root + volume + thumbs row.
2. If the row is `ready` with the current key, read the image from disk. `last_used` is updated at most once per day.
3. If the row is `failed` with the current generator version, report `Unavailable`.
4. Otherwise report `Miss` if the file exists, or `Unavailable` if it doesn't.

**Generate (slow path):**
- `QLThumbnailGenerator.generateBestRepresentation` with `RepresentationTypes::All`, so unknown types fall back to the Finder icon. The call blocks on a channel with a 20 s timeout.
- **Encoding:** `NSBitmapImageRep` → PNG for icons and alpha-capable formats, JPEG at quality 0.82 otherwise.
- **Writing:** atomic (temp file + rename), then the `thumbs` row is upserted and any older image for that file is deleted.
- **Failures** are recorded with the generator tag, so they aren't retried until `GENERATOR_VERSION` is bumped.
- **Side effect:** for images with no recorded dimensions, `imagesize` reads only the header and fills in `files.width/height`.

**Eviction:** after every 64 renders, if the total bytes exceed the budget (2 GB by default), the least recently used rows are deleted until the total is under 90% of the budget.

**Pool** (`pool.rs`):
- A `VecDeque` with a `Condvar`. Workers take the **newest** job first.
- When the queue goes over capacity, the **oldest** job is dropped and its `on_drop` callback runs.

### 6.7 `thumb://` protocol (`src-tauri/src/thumb_protocol.rs`)

```
thumb://localhost/<library-id>/<file-id>/<size-class>?v=<mtime>-<size>
```

1. Parse the path. A malformed path returns **400**.
2. On `thumb-io`, call `lookup`:
   - **Hit:** 200, image bytes.
   - **Unavailable:** 404.
   - **Miss:** go to step 3.
3. On `thumb-render`, call `generate`:
   - Success: 200.
   - No image: 404.
   - Dropped from an overflowing queue: **503**. The UI keeps its placeholder, and the request is retried when the cell remounts.

Responses carry `Cache-Control: public, max-age=31536000, immutable`. The `?v=` query string busts the cache when the file changes.

## 7. IPC reference

Rust parameters are `snake_case`; JavaScript passes `camelCase` (Tauri converts). All DTOs serialise as camelCase. Errors are returned as strings.

| Command | Arguments | Returns |
|---|---|---|
| `list_libraries` | — | `LibrarySummary[]` |
| `create_library` | `name` | `LibrarySummary` |
| `open_library` | `id` | `LibrarySummary` |
| `rename_library` | `id, name` | — |
| `library_stats` | `libraryId` | `LibraryStats` |
| `list_files` | `libraryId, query: FileQuery` | `FilePage` |
| `add_roots` | `libraryId, paths: string[]` | `RootInfo[]` (the new roots) |
| `remove_root` | `libraryId, rootId` | — (also cancels a running scan) |
| `scan_root` | `libraryId, rootId, onProgress: Channel<ScanProgress>` | final `ScanProgress` (one scan per root at a time) |
| `cancel_scan` | `libraryId, rootId` | — |

**Source** is a tagged union: `{type:"all"}`, `{type:"kind", kind}`, `{type:"root", id}`, and so on.
**SortKey** is one of `name | mtime | addedAt | size | kind`.

## 8. Frontend

### 8.1 State (`store.ts`, Zustand)
- **Data:** `library`, `isDemo`, `stats`, `tags`, `collections`, `scans` (progress per root), and `dataVersion` (bumped when contents change).
- **View:** `source`, `query`, `view`, `zoom`, `sort`, `inspectorOpen`, `expandedTags`.
- **Selection:** `selection` is a `Map<id, FileItem>`, so the inspector needs no extra fetch. `anchorIndex` drives ⇧-range selection.
- **Actions:**
  - `setLibrary` triggers `refreshStats`, then `scanAll`.
  - `addFolders` opens the native picker, calls `add_roots`, then scans each new root.
  - `removeRoot` shows a native confirm dialog first.
  - `scanRoot` streams progress over a `Channel`. While a scan runs, it bumps `dataVersion` and refreshes stats at most every 1.5 s; it does both again at the end.

### 8.2 Data window (`lib/useFiles.ts`)
Views consume a single interface:

```ts
interface FileWindow { total: number; get(i): FileItem | undefined; ensure(start, end): void; loading: boolean }
```

- **Native:**
  - Pages of 300 rows are cached per query key (library + source + debounced query + sort).
  - `ensure` fetches the pages missing for the visible range.
  - A `dataVersion` bump refetches the pages already loaded **in place**, so rows don't flicker during scans.
  - Stale responses are discarded by comparing cache identity.
- **Demo:** the same interface over in-memory filtering of the demo dataset. Used when running in a plain browser (`npm run dev`).

### 8.3 Views
- **Grid:** the column count comes from the container width and zoom. TanStack Virtual virtualises *rows*. Unloaded cells render skeletons.
- **ListView:** a virtualised table with a sticky header and sortable columns.
- **Thumb:**
  - **Real files** load `thumb://` into an `<img>` laid over a type placeholder, fading in on load. `drop-shadow` gives photos and transparent icons a consistent edge.
  - **Demo files** use generated gradient artwork.
- **Inspector:** reads directly from the selection map.

### 8.4 Design system (`index.css`)
- **Colours:** Apple semantic colour tokens (label 1–3, fill 1–3, separator, content), with light and dark values. The system accent comes through the CSS `AccentColor` keyword. The 13 Apple system tag colours are defined as `--sys-*`.
- **Mapping:** tokens are exposed to Tailwind through `@theme inline` (`text-label-2`, `bg-fill`, …).
- **Native window:** overlay title bar, inset traffic lights, the native `sidebar` vibrancy via `windowEffects`, and `data-tauri-drag-region` on the toolbar and sidebar header.
- **Accessibility:** `prefers-reduced-motion` and `prefers-reduced-transparency` are honoured.

## 9. Security and safety model

| Control | Where |
|---|---|
| No `fs` plugin permission for the webview; only `core:default`, window dragging, and `dialog:allow-open/ask/message` | `capabilities/default.json` |
| CSP: `default-src 'self'`; images from `self`, `data:`, `blob:`, `thumb:` | `tauri.conf.json` |
| Core reads only: `read_dir`, `lstat`, QuickLook, header reads for dimensions | `scan.rs`, `thumbs/` |
| All writes go to the app's own data directory (DBs, thumbnails) | `store.rs`, `thumbs/mod.rs` |
| Library ids validated as UUIDs before use in paths | `AppStore::library_dir` |
| Parameterised SQL everywhere; FTS terms quoted, LIKE patterns escaped | `library.rs` |
| Destructive catalogue actions confirmed with native dialogs | `store.ts` (`removeRoot`) |

The planned `file_ops` module (M7) will be the **only** code allowed to modify user files: rename, move and trash. It will require a user-confirmed operation token and journal each operation to `file_op_log` for undo.

## 10. Testing and benchmarks

```sh
cargo test --workspace          # 17 tests
cargo clippy --workspace --all-targets
npm run build                   # tsc + vite
```

| Test area | Covers |
|---|---|
| `store` | Create/list/open/rename libraries, bad input, path-escape rejection, idempotent migrations, FTS trigram, self-loop rejection |
| `volumes` | Splitting a path into volume + relative path; resolving by UUID |
| `kinds` | Extensions, packages |
| `scan` | First and incremental scans, hidden/junk/package rules, edits, rename/move relinking (ids kept, FTS updated), missing → recovered, cancel safety, overlap rejection, removal leaves disk intact, paging and sorting, stats |
| `thumbs` | Key invalidation; real QuickLook render of PNG and text; cache hits; dimensions recorded; eviction under budget; LIFO pool drops the oldest |
| `thumb_protocol` | URL parsing |

**Benchmarks** (release build, Apple Silicon):

| Scenario | Result |
|---|---|
| First scan, 100,000 files | 1.2 s |
| Rescan with no changes | 0.13 s |
| Page query (300 rows at offset 5,000) | 4–16 ms |
| Stats over 100k files | 54 ms |
| QuickLook render (mixed types, 4 threads) | ~38 ms per file |
| Cached thumbnail read | ~0.4 ms |

```sh
cargo run --release -p flib-cli -- bench-scan   /path/to/folder [db-dir]
cargo run --release -p flib-cli -- bench-thumbs /path/to/folder [db-dir]
```

## 11. Running and building

**Requirements:** Node 20+, Rust stable (rustup), Xcode Command Line Tools.

```sh
npm install
npm run tauri dev      # native app (hot-reloads the UI; rebuilds Rust on change)
npm run dev            # UI only, in a browser, with the demo library
npm run tauri build    # → target/release/bundle/{macos,dmg}
```

Logs use `tracing`. Set `RUST_LOG=debug` for scanner and thumbnail detail.

## 12. Extending the code

**Add an IPC command:**
1. Implement the logic in `flib-core`, with a test.
2. Add a `#[tauri::command]` in `src-tauri/src/commands.rs` that uses `blocking(...)`.
3. Register it in `generate_handler!` in `lib.rs`.
4. Add the TS type to `types.ts` and a wrapper to `native` in `api.ts`.

**Change the schema:** append a new string to `LIBRARY_MIGRATIONS`. Never edit an existing one.

**Change thumbnail output:** bump `GENERATOR_VERSION`. Existing cache entries and recorded failures are then regenerated lazily.

**Add a sidebar source:** add a variant to `Source` (Rust `model.rs` and TS `types.ts`), handle it in `Library::list_files` and in the demo filter in `useFiles.ts`, then add a row in `Sidebar.tsx`.

## 13. Known limitations (current version)

- ⌘A selects only rows already loaded. A full selection query comes with M4.
- No live file watching yet. Changes are picked up on library open or manual rescan (M7).
- Relinking works within one root, not across roots.
- Thumbnails are generated when an item is shown, not prefetched in the background.
- Video duration isn't extracted yet (M6).
- The tag, field and collection tables exist, but their UI arrives in M3 and M5.

## 14. Roadmap

| Milestone | Scope |
|---|---|
| M0 ✅ | Skeleton, schema, UI shell |
| M1 ✅ | Roots, volumes, scanner, relinking, paged queries |
| M2 ✅ | QuickLook thumbnails, cache, `thumb://` |
| M3 | Tags: CRUD, colours, nesting (closure maintenance, cycle prevention), assign, drag-to-tag |
| M4 | Query AST, search syntax, SQL compiler, keyset paging, ranking |
| M5 | Custom fields, manual and smart collections, rule builder |
| M6 | Previews (image, video/audio with Range, PDF, text, fonts), Space → QLPreviewPanel |
| M7 | FSEvents watcher, relink UI, backups, `file_ops` + undo |
| M8 | Text extraction + `fts_content`, duplicate finder |
| M9 | XMP/JSON sidecar export, import-by-copy, portable libraries |
