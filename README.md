# Library

A local-first macOS library for every kind of file: tags (nested, coloured), custom fields,
smart collections, fast search, thumbnails and previews. **Original files are never moved or modified.**

Architecture, research notes and decisions: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
User guide + developer guide: [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).

## Layout
```
crates/core/   Rust: database, migrations, library registry, volumes, scanner, paged queries
crates/cli/    `flib bench-scan <folder>`: indexing/query benchmark
src-tauri/     Tauri 2 shell: IPC commands, window, capabilities (no fs write access for the UI)
src/           React + TypeScript + Tailwind UI
assets/        App icon source (regenerate sizes with `npx tauri icon assets/app-icon.svg -o src-tauri/icons`)
```

## Requirements
- Node 20+
- Rust (stable) via [rustup](https://rustup.rs)
- Xcode Command Line Tools

## Develop
```sh
npm install
npm run tauri dev     # native app with real data in ~/Library/Application Support/dev.filelibrary.desktop
npm run dev           # browser-only UI preview at http://localhost:1420 with a demo library
cargo test -p flib-core
```

## Build
```sh
npm run tauri build   # → src-tauri/target/release/bundle/{macos,dmg}
```

## Status
- **M0 done:** create/open/rename libraries, schema, UI shell (grid, list, sidebar, inspector).
- **M1 done:** add folders, incremental scans with live progress, volume-anchored roots (offline drives),
  automatic relinking of moved/renamed files, paged queries.
  Benchmark (100k files, release, Apple Silicon): first scan 1.2 s, unchanged rescan 0.13 s, page query 4–16 ms.
- **M2 done:** QuickLook thumbnails for every file type (photos incl. HEIC/RAW, video frames, PDF pages,
  Office/iWork, fonts, app icons), cached on disk (2 GB LRU budget), served via `thumb://`, newest-first rendering.
  Measured: ~38 ms per render (4 threads), 0.4 ms per cached read.
- **Next, M3:** tags (create, colour, nest, assign; drag-to-tag).

```sh
cargo run --release -p flib-cli -- bench-scan /path/to/folder
cargo run --release -p flib-cli -- bench-thumbs /path/to/folder
```
