# Crates

A local-first macOS library for every kind of file: nested and coloured tags, custom fields, smart collections,
fast search, thumbnails and previews. **Original files are never moved or modified.**

Crates is being rebuilt as a native macOS app (Swift, SwiftUI + AppKit, GRDB/SQLite). The first implementation
(Tauri + React + Rust, milestones M0–M2) is kept in [`legacy/tauri/`](legacy/tauri/) as the reference until the
native app reaches the same point (milestone S4).

| Milestone | Status |
|---|---|
| S0 Feasibility spikes | ✅ Done: [results](docs/S0-FEASIBILITY.md) |
| S1 Core foundation (`CratesCore`, database, migrations) | Next |
| S2–S11 | Planned: see [ARCHITECTURE.md §3](docs/ARCHITECTURE.md#part-3-delivery-plan) |

## Repository layout

```
Resources/        App resources (master app icon; asset catalog, Info.plist and entitlements from S1)
docs/             ARCHITECTURE.md (the main reference) and S0-FEASIBILITY.md
legacy/tauri/     Reference implementation: Rust core, React UI, Tauri shell, with its own README and guide
```

Added from S1 onwards:

```
Crates.xcodeproj  Xcode project
App/              App target: SwiftUI scenes and AppKit-backed views
Packages/CratesCore/
  Sources/CratesCore/    Storage, model, volumes, indexing, query, tags, thumbnails, file operations
  Sources/crates-bench/  Benchmark CLI
  Tests/CratesCoreTests/ Package tests (unit, legacy parity)
Tests/            App-level tests (UI, integration)
```

## Requirements

- macOS 15 or later
- **Xcode** (the Command Line Tools alone can't build SwiftUI macros)
- For the legacy app: Node 20+, Rust stable, see [legacy/tauri/README.md](legacy/tauri/README.md)

## Build

Native app: available from S1 (`open Crates.xcodeproj`, or `swift test --package-path Packages/CratesCore`).

Legacy app:
```sh
cd legacy/tauri
npm install
npm run tauri build -- --bundles app   # → legacy/tauri/target/release/bundle/macos/Library.app
cargo test -p flib-core
```

Both apps use the same data location, `~/Library/Application Support/dev.filelibrary.desktop/`, and the same database format.

## Principles

- Read-only towards your files. Renames, moves and trash only happen as explicit, confirmed, undoable operations.
- One SQLite database per library, outside your folders, so read-only folders and external drives work.
- No network access.

S0 spike code and raw measurements are archived at git tag `s0-spikes` and are not part of `main`.
