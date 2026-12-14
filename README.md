# Crates

A native macOS app for organising every kind of file, local-first: libraries of folders and drives, with nested and
coloured tags, custom fields, smart collections, fast search, thumbnails and previews planned on top.
**Original files are never moved or modified.**

Crates is built from scratch with Swift 6, SwiftUI and AppKit, Swift Concurrency and GRDB on SQLite.

An earlier prototype (Tauri + React + Rust, milestones M0–M2) lives in [`legacy/tauri/`](legacy/tauri/). It is a reference
and a source of data-compatibility requirements, not the design Crates follows. Crates opens the libraries the prototype created and
keeps their database format, so both can be used side by side until the prototype is retired at milestone S4.

**Working today:** create, list, rename and switch libraries; add folders and drives; scan them natively (renames and moves
followed, drives that are unplugged kept as offline); verified backups before any database change; one window per library
with a sidebar folder tree, a library overview, a sortable folder browser with back/forward, an inspector and menus.
**Next:** the file grid, list and thumbnails (S4), then tags, search and the rest of the plan.

| Milestone | Status |
|---|---|
| S0 Feasibility spikes | ✅ Done: [results](docs/S0-FEASIBILITY.md) |
| S1 Core foundation (`CratesCore`, database, migrations, library list) | ✅ Done |
| S2 Native file scanner, volumes, backups | ✅ Done: [notes](docs/ARCHITECTURE.md#s2-notes-2026-12-14) |
| S3 App interface and navigation | ✅ Done: [notes](docs/ARCHITECTURE.md#s3-notes-2026-12-14) |
| S4–S11 | Planned: see [ARCHITECTURE.md §3](docs/ARCHITECTURE.md#part-3-delivery-plan) |

## Repository layout

```
Crates.xcodeproj         Xcode project: the Crates app target and a shared scheme
App/                     App target: SwiftUI scenes and views (library list; a window per library with folders and scans)
Packages/CratesCore/     Swift package with all storage and logic, no UI imports
  Sources/CratesCore/      Storage (database, migrations, registry, backups), Indexing (walker, rules, classifier,
                           change detection, writer, indexer), Volumes, Model, errors
  Tests/CratesCoreTests/   Package tests, including legacy compatibility tests and their fixtures
Tools/legacy-check/      Rust tool that checks the Swift app against the legacy core (removed with legacy/)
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
xcodebuild -project Crates.xcodeproj -scheme Crates build               # the app
open Crates.xcodeproj                                                   # or build and run in Xcode
```
Debug builds only open a data directory passed as `-CratesDataDirectory <folder>`; the shared scheme passes the
git-ignored `.dev-data/` folder, so development never touches real libraries. Release builds default to the shared data
location below.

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
```

Legacy app:
```sh
cd legacy/tauri
npm install
npm run tauri build -- --bundles app   # → legacy/tauri/target/release/bundle/macos/Library.app
cargo test -p flib-core
```

Both apps use the same data location, `~/Library/Application Support/dev.filelibrary.desktop/`, and the same database format.
Crates backs a database up before it first writes to it; see [docs/RECOVERY.md](docs/RECOVERY.md) to restore one.

## Principles

- Read-only towards your files: Crates only reads your folders. File operations (rename, move, trash) are planned for S9 and
  will only ever happen as explicit, confirmed, undoable actions.
- One SQLite database per library, outside your folders, so read-only folders and external drives work.
- No network access.

S0 spike code and raw measurements are archived outside `main` and not published; the results are in
[docs/S0-FEASIBILITY.md](docs/S0-FEASIBILITY.md).
