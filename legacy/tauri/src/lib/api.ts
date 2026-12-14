// Single entry point for talking to the Rust core.
// Inside Tauri it uses IPC; in a plain browser (`npm run dev`) it falls back to
// an in-memory demo so the interface can be designed without a native build.

import { Channel, invoke } from "@tauri-apps/api/core";
import type { FilePage, FileQuery, FileRow, FileItem, FileKind, FileStatus, LibraryStats, LibrarySummary, RootInfo, ScanProgress } from "./types";

export const isTauri = typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;

const DEMO_KEY = "flib.demo.libraries";

function demoLibraries(): LibrarySummary[] {
  try {
    const raw = localStorage.getItem(DEMO_KEY);
    if (raw) return JSON.parse(raw) as LibrarySummary[];
  } catch {
    /* fall through to seed */
  }
  const seeded: LibrarySummary[] = [
    { id: "demo", name: "Demo Library", createdAt: Date.now(), lastOpenedAt: null, fileCount: 640, tagCount: 18 },
  ];
  localStorage.setItem(DEMO_KEY, JSON.stringify(seeded));
  return seeded;
}

function saveDemo(libs: LibrarySummary[]) {
  localStorage.setItem(DEMO_KEY, JSON.stringify(libs));
}

export const api = {
  listLibraries(): Promise<LibrarySummary[]> {
    if (isTauri) return invoke("list_libraries");
    return Promise.resolve(demoLibraries());
  },

  createLibrary(name: string): Promise<LibrarySummary> {
    if (isTauri) return invoke("create_library", { name });
    const trimmed = name.trim();
    if (!trimmed) return Promise.reject(new Error("library name can't be empty"));
    const lib: LibrarySummary = {
      id: crypto.randomUUID(), name: trimmed, createdAt: Date.now(),
      lastOpenedAt: null, fileCount: 0, tagCount: 0,
    };
    saveDemo([lib, ...demoLibraries()]);
    return Promise.resolve(lib);
  },

  openLibrary(id: string): Promise<LibrarySummary> {
    if (isTauri) return invoke("open_library", { id });
    const libs = demoLibraries();
    const lib = libs.find((l) => l.id === id);
    if (!lib) return Promise.reject(new Error(`library not found: ${id}`));
    lib.lastOpenedAt = Date.now();
    saveDemo(libs);
    return Promise.resolve(lib);
  },

  renameLibrary(id: string, name: string): Promise<void> {
    if (isTauri) return invoke("rename_library", { id, name });
    const libs = demoLibraries();
    const lib = libs.find((l) => l.id === id);
    if (lib) lib.name = name.trim();
    saveDemo(libs);
    return Promise.resolve();
  },
};

/** Library contents. Native only: the browser preview uses demo data in the store instead. */
export const native = {
  stats: (libraryId: string) => invoke<LibraryStats>("library_stats", { libraryId }),
  listFiles: (libraryId: string, query: FileQuery) => invoke<FilePage>("list_files", { libraryId, query }),
  addRoots: (libraryId: string, paths: string[]) => invoke<RootInfo[]>("add_roots", { libraryId, paths }),
  removeRoot: (libraryId: string, rootId: number) => invoke<void>("remove_root", { libraryId, rootId }),
  cancelScan: (libraryId: string, rootId: number) => invoke<void>("cancel_scan", { libraryId, rootId }),
  scanRoot(libraryId: string, rootId: number, onProgress: (p: ScanProgress) => void): Promise<ScanProgress> {
    const ch = new Channel<ScanProgress>();
    ch.onmessage = onProgress;
    return invoke<ScanProgress>("scan_root", { libraryId, rootId, onProgress: ch });
  },
};

export function rowToItem(r: FileRow): FileItem {
  return {
    id: r.id,
    name: r.name,
    ext: r.ext,
    kind: r.kind as FileKind,
    path: r.path,
    size: r.size,
    mtime: r.mtime,
    addedAt: r.addedAt,
    width: r.width ?? undefined,
    height: r.height ?? undefined,
    durationMs: r.durationMs ?? undefined,
    rating: r.rating,
    tagIds: r.tagIds,
    status: r.status as FileStatus,
  };
}

export function errorMessage(e: unknown): string {
  if (typeof e === "string") return e;
  if (e instanceof Error) return e.message;
  return "Something went wrong.";
}
