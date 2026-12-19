# Crates

A native macOS app for **organising and discovering files through tags**, local-first. Add the folders and drives you already
have; Crates indexes them in place, you tag files and arrange the tags into hierarchies, and you find anything again by picking
tags, shown as thumbnails, without remembering where it is stored. Folders stay available as sources and a secondary way to
browse. **Original files are never moved or modified** unless you explicitly ask.

How it is meant to work:
1. Add existing folders and drives to a library.
2. Crates indexes the files without moving or changing them.
3. Assign descriptive tags, to one file or many at once.
4. Organise tags into hierarchies (searching *Animals* also finds files tagged *Cat*).
5. Search by selecting or typing tags: all of them, any of them, or excluding some, combined with file type and other details.
6. See the matching files as a grid of thumbnails or a list.
7. Preview, inspect and open them.

Crates is built from scratch with Swift 6, SwiftUI and AppKit, Swift Concurrency and GRDB on SQLite.

An earlier prototype (Tauri + React + Rust, milestones M0–M2) lives in [`legacy/tauri/`](legacy/tauri/). It is a reference
and a source of data-compatibility requirements, not the design Crates follows. Crates opens the libraries the prototype created and
keeps their database format. After milestone S4 the prototype is frozen (no further changes) but kept in the repository, and
Crates libraries stay openable by it until a future database migration (v3) is needed.

**Working today:** create, list, rename and switch libraries; add folders and drives; scan them natively (renames and moves
followed, drives that are unplugged kept as offline); verified backups before any database change; one window per library
with a sidebar (All Files, Untagged, Recently Added, Missing & Offline, and the folder tree), a thumbnail grid and a sortable
list for every place (Quick Look, filter by name, drag out as copies, keyboard navigation), back/forward, a library overview,
an inspector with a preview, and menus; tags (S5): a tag tree in the sidebar with counts, creating, renaming, colouring,
moving and deleting tags (with exact undo), aliases, tagging one or many files from the inspector, ⌘T or by dropping them on
a tag, and a tag's page showing its files and its subtags' files; search (S6): find files by several tags at once (All or
Any, each tag finding its subtags' files too, and tags to exclude), combined with kind, location and date filters, in the
same grid and list (Library ▸ Search Library, ⌥⌘F); collections and saved searches (S7): collections of files you choose,
in the order you add them (sidebar, Add to Collection, the inspector), and searches saved by name that run again whenever
you open them, with unsaved edits kept to the window and never widening when a tag or folder they name is gone. S7 is
implemented and in review.
**Next:** the [tag-first plan](docs/ARCHITECTURE.md#product-direction-tag-first-discovery-approved-2026-12-14), approved
2026-12-14: metadata and advanced filtering (S8), and the rest below.

| Milestone | Status |
|---|---|
| S0 Feasibility spikes | ✅ Done: [results](docs/S0-FEASIBILITY.md) |
| S1 Core foundation (`CratesCore`, database, migrations, library list) | ✅ Done |
| S2 Native file scanner, volumes, backups | ✅ Done: [notes](docs/ARCHITECTURE.md#s2-notes-2026-12-14) |
| S3 App interface and navigation | ✅ Done: [notes](docs/ARCHITECTURE.md#s3-notes-2026-12-14) |
| S4 Visual results: a reusable grid/list/thumbnail results view (folders first, then tags, filters, collections), Quick Look | ✅ Done: [notes](docs/ARCHITECTURE.md#s4-notes-2026-12-14) |
| S5 Tags: management, hierarchy, assignment | ✅ Done: [notes](docs/ARCHITECTURE.md#s5-notes-2026-12-17) |
| S6 Tag search and filters (AND / OR / NOT, type, location, dates) | ✅ Done: [notes](docs/ARCHITECTURE.md#s6-notes-2026-12-18) |
| S7 Collections and saved searches | Implemented, in review: [notes](docs/ARCHITECTURE.md#s7-notes-2026-12-18) |
| S8 Metadata and advanced filtering | Planned |
| S9 Duplicates and content identity | Planned |
| S10 File operations (rename, move, trash; confirmed and undoable) | Planned |
| S11 Live updates and performance | Planned |
| S12 Polish and distribution | Planned |

The order and scope above are the approved [revised roadmap](docs/ARCHITECTURE.md#revised-roadmap-d10).

Tag rules (S5): new changes give a tag one parent (tags stored with several are read and kept); names are unique ignoring
case and width, not accents, among tags with the same disambiguation, aliases included; a selected tag shows its subtags'
files too; deleting a tag asks first, removes only that tag from its files (it is never moved onto another tag), moves its
subtags to its parent or to the top level with their files intact, and can be undone exactly. Every tag change is one
transaction with exact Undo and Redo for the window's session; full database backups are made before schema migrations
(verified), not before ordinary tagging. Details: [S5 notes](docs/ARCHITECTURE.md#s5-notes-2026-12-17).

Search rules (S6): a tag in a search finds files with that tag or any tag inside it, each file once; with several tags,
All (the default) needs every one and Any needs at least one; an excluded tag leaves out files with it or any tag inside
it, and wins over an included one; kind, location (a folder and everything in it) and date (modified, created or added)
filters must also hold; a search with nothing set shows every file; tags deleted since are dropped from the search,
with a notice that names them and offers Restore once Undo brings them back.
Searching only reads the database. Details: [S6 notes](docs/ARCHITECTURE.md#s6-notes-2026-12-18).

Collection and saved-search rules (S7): both live in the existing `collections` table (no migration) and are flat; names
are unique per kind, ignoring case and width. A collection holds files in the order added; removing files or deleting the
collection never touches the files, asks first when deleting, and undoes exactly. A saved search stores its tags and
folder by identity: a tag that is gone makes an All search match nothing and contributes nothing to an Any search (an Any
search with none left matches nothing), a missing excluded tag is ignored, and a folder that moved, was replaced or is
gone matches nothing until you repair it and save. Date presets stay relative. Edits apply at once in their window and
are kept only when saved; closing, quitting or switching library asks first. New tag, folder and collection ids are
never reused. Details: [S7 notes](docs/ARCHITECTURE.md#s7-notes-2026-12-18).

## Repository layout

```
Crates.xcodeproj         Xcode project: the Crates app target and a shared scheme
App/                     App target: models, commands and SwiftUI views (a window per library: sidebar, browser, inspector);
                         App/Results/ holds the reusable AppKit grid, list and Quick Look support
Packages/CratesCore/     Swift package with all storage and logic, no UI imports
  Sources/CratesCore/      Storage (database, migrations, registry, backups), Indexing (walker, rules, classifier,
                           change detection, writer, indexer), Volumes, Results (result sources → SQL → file ids),
                           Thumbnails (Quick Look thumbnails, memory and disk cache), Model, errors
  Tests/CratesCoreTests/   Package tests, including legacy compatibility tests and their fixtures
Tools/legacy-check/      Rust tool that checks the Swift app against the legacy core (frozen with legacy/)
Resources/               App resources (master app icon)
docs/                    ARCHITECTURE.md (the main reference), RECOVERY.md (restoring backups), S0-FEASIBILITY.md
legacy/tauri/            Earlier prototype, kept for reference: Rust core, React UI, Tauri shell, with its own README and guide
```

## Requirements

- macOS 15 or later
- **Xcode** (the Command Line Tools alone can't build SwiftUI macros)
- For the legacy app: Node 20+, Rust stable, see [legacy/tauri/README.md](legacy/tauri/README.md)

## Build

Native app:
```sh
swift test --package-path Packages/CratesCore                          # package tests
xcodebuild -project Crates.xcodeproj -scheme Crates build               # the app (Debug)
open Crates.xcodeproj                                                   # or build and run in Xcode
```
Three configurations: **Debug** and **Release** are development builds ("Crates Dev", bundle identifier
`dev.filelibrary.crates.dev`) and only open a data directory passed as `-CratesDataDirectory <folder>`; without one they
open nothing and say so, whoever launches them (a double-click, Xcode, a crash dialog's "Reopen"). The shared scheme passes
the git-ignored `.dev-data/` folder. Only **Distribution** (used by Product ▸ Archive; "Crates", `dev.filelibrary.crates`)
defaults to the shared data location below.

Compatibility check against the legacy core (writes only into the folder you give it):
```sh
cd Tools/legacy-check && cargo build --release
CRATES_RUST_CHECK_DIR=/tmp/crates-check swift test --package-path ../../Packages/CratesCore \
    --filter writesADataDirectoryForTheRustCheck
./target/release/legacy-check verify /tmp/crates-check

# Scan the same generated folder with both scanners, compare the rows, and cross-rescan (bulk count optional)
./compare-scans.sh /tmp/crates-compare 100000
```

Optional package tests, each switched on by an environment variable:
```sh
CRATES_DISK_IMAGE_TESTS=1 swift test --package-path Packages/CratesCore --filter ExternalVolumeTests   # attaches a small disk image
CRATES_BENCH_CONTENT=<folder> swift test -c release -Xswiftc -enable-testing --package-path Packages/CratesCore --filter ScanBenchmarkTests
# Builds a generated library in a new scratch folder (refuses ~/Library and existing folders), then benchmarks its result queries
CRATES_DEV_DATA=<new folder> CRATES_DEV_CONTENT=<folder to index> swift test --package-path Packages/CratesCore --filter DevelopmentLibrary
CRATES_BENCH_DATA=<data folder> CRATES_BENCH_LIBRARY=<library id> swift test -c release --package-path Packages/CratesCore --filter ResultBenchmark
# Adds sample tags to a new development library (with CRATES_DEV_DATA and CRATES_DEV_CONTENT as above)
CRATES_DEV_TAGS=<number of tags> …
# Times tag operations on a generated library of 250 000 files, 5 000 tags and a million assignments
CRATES_TAG_BENCH=1 swift test -c release -Xswiftc -enable-testing --package-path Packages/CratesCore --filter TagBenchmarkTests
# Times tag searches (AND / OR / NOT with kind, location and date filters) on a generated 250 000-file library
CRATES_SEARCH_BENCH=1 swift test -c release -Xswiftc -enable-testing --package-path Packages/CratesCore --filter SearchBenchmarkTests
# Times collections and saved searches on a generated 250 000-file library with 500 collections
CRATES_COLLECTIONS_BENCH=1 swift test -c release -Xswiftc -enable-testing --package-path Packages/CratesCore --filter CollectionBenchmarkTests
```
The app's scrolling benchmark runs a scripted scroll through the grid and the list and writes its measurements as JSON:
`Crates.app/Contents/MacOS/Crates -CratesDataDirectory <data folder> -CratesBenchmark <output.json>` (it takes the window's
focus for about 40 seconds, then quits). Use the Release configuration for it: a development build, so a crash relaunch
without the arguments opens nothing (see [ARCHITECTURE.md, Release-launch safety](docs/ARCHITECTURE.md#release-launch-safety-2026-12-17)).

Legacy app:
```sh
cd legacy/tauri
npm install
npm run tauri build -- --bundles app   # → legacy/tauri/target/release/bundle/macos/Library.app
cargo test -p flib-core
```

Both apps use the same data location, `~/Library/Application Support/dev.filelibrary.desktop/`, and the same database format.
Crates keeps its thumbnail cache separately, in `~/Library/Caches/dev.filelibrary.crates/Thumbnails/` (at most 2 GB per
library; safe to delete).
Opening a library only reads it. Crates backs a database up before it first changes it, and records a library as opened
at that first change; see [docs/RECOVERY.md](docs/RECOVERY.md) to restore a backup.

## Principles

- Tags are independent of folders: a file can have many tags and is found through them wherever it is stored.
- Read-only towards your files: Crates only reads your folders. File operations (rename, move, trash) are planned (S10 in the
  roadmap) and will only ever happen as explicit, confirmed, undoable actions.
- One SQLite database per library, outside your folders, so read-only folders and external drives work.
- No network access.

S0 spike code and raw measurements are archived outside `main` and not published; the results are in
[docs/S0-FEASIBILITY.md](docs/S0-FEASIBILITY.md).
