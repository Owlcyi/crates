import { create } from "zustand";
import { useMemo } from "react";
import { ask, message, open as openDialog } from "@tauri-apps/plugin-dialog";
import { demoCollections, demoTags, generateDemoFiles } from "./lib/demo";
import { errorMessage, isTauri, native } from "./lib/api";
import type {
  Collection, FileItem, LibraryStats, LibrarySummary, RootInfo, ScanProgress, SortKey, Source, Tag,
} from "./lib/types";

export type ViewMode = "grid" | "list";

interface State {
  library: LibrarySummary | null;
  isDemo: boolean;
  demoFiles: FileItem[];
  stats: LibraryStats | null;
  tags: Tag[];
  collections: Collection[];
  /** Active or most recent scan per root. */
  scans: Record<number, ScanProgress>;
  /** Bumped when library contents change, so file pages refetch. */
  dataVersion: number;

  source: Source;
  query: string;
  view: ViewMode;
  zoom: number;
  sort: { key: SortKey; asc: boolean };
  inspectorOpen: boolean;
  selection: Map<number, FileItem>;
  anchorIndex: number | null;
  expandedTags: Set<number>;

  setLibrary(lib: LibrarySummary | null): void;
  refreshStats(): Promise<void>;
  addFolders(): Promise<void>;
  removeRoot(root: RootInfo): Promise<void>;
  scanRoot(rootId: number): Promise<void>;
  scanAll(): Promise<void>;
  cancelScan(rootId: number): void;

  setSource(s: Source): void;
  setQuery(q: string): void;
  setView(v: ViewMode): void;
  setZoom(z: number): void;
  setSort(key: SortKey): void;
  toggleInspector(): void;
  select(item: FileItem, index: number, mode: "replace" | "toggle" | "range", itemAt: (i: number) => FileItem | undefined): void;
  selectItems(items: FileItem[]): void;
  clearSelection(): void;
  toggleTagExpanded(id: number): void;
}

export const ZOOM_MIN = 110;
export const ZOOM_MAX = 340;
const REFRESH_DURING_SCAN_MS = 1500;

export const useStore = create<State>((set, get) => ({
  library: null,
  isDemo: false,
  demoFiles: [],
  stats: null,
  tags: [],
  collections: [],
  scans: {},
  dataVersion: 0,

  source: { type: "all" },
  query: "",
  view: "grid",
  zoom: 180,
  sort: { key: "mtime", asc: false },
  inspectorOpen: true,
  selection: new Map(),
  anchorIndex: null,
  expandedTags: new Set([1, 5, 6]),

  setLibrary(lib) {
    const demo = !isTauri && lib !== null;
    set({
      library: lib,
      isDemo: demo,
      demoFiles: demo && lib?.id === "demo" ? generateDemoFiles() : [],
      tags: demo && lib?.id === "demo" ? demoTags : [],
      collections: demo && lib?.id === "demo" ? demoCollections : [],
      stats: null,
      scans: {},
      source: { type: "all" },
      query: "",
      selection: new Map(),
      anchorIndex: null,
    });
    if (lib && !demo) {
      // Show what we have immediately, then bring it up to date in the background.
      void get().refreshStats().then(() => get().scanAll());
    }
  },

  async refreshStats() {
    const lib = get().library;
    if (!lib || get().isDemo) return;
    try {
      const stats = await native.stats(lib.id);
      if (get().library?.id === lib.id) set({ stats });
    } catch (e) {
      console.error("stats failed", e);
    }
  },

  async addFolders() {
    const lib = get().library;
    if (!lib || get().isDemo) return;
    const picked = await openDialog({ directory: true, multiple: true, title: "Add Folders to Library" });
    const paths = picked === null ? [] : Array.isArray(picked) ? picked : [picked];
    if (!paths.length) return;
    try {
      const roots = await native.addRoots(lib.id, paths);
      await get().refreshStats();
      for (const r of roots) await get().scanRoot(r.id);
    } catch (e) {
      await message(errorMessage(e), { title: "Couldn't Add Folder", kind: "error" });
    }
  },

  async removeRoot(root) {
    const lib = get().library;
    if (!lib) return;
    const ok = await ask(
      `Tags and info for ${root.fileCount.toLocaleString()} items in this folder will be removed from the library. Files on disk aren't affected.`,
      { title: `Remove “${root.name}” from the library?`, kind: "warning", okLabel: "Remove", cancelLabel: "Cancel" },
    );
    if (!ok) return;
    try {
      await native.removeRoot(lib.id, root.id);
      const { source } = get();
      if (source.type === "root" && source.id === root.id) get().setSource({ type: "all" });
      set((s) => ({ dataVersion: s.dataVersion + 1, selection: new Map() }));
      await get().refreshStats();
    } catch (e) {
      await message(errorMessage(e), { title: "Couldn't Remove Folder", kind: "error" });
    }
  },

  async scanRoot(rootId) {
    const lib = get().library;
    if (!lib || get().isDemo) return;
    let lastRefresh = Date.now();
    let lastAdded = 0;
    const onProgress = (p: ScanProgress) => {
      if (get().library?.id !== lib.id) return;
      set((s) => ({ scans: { ...s.scans, [rootId]: p } }));
      if (p.added !== lastAdded && Date.now() - lastRefresh > REFRESH_DURING_SCAN_MS) {
        lastRefresh = Date.now();
        lastAdded = p.added;
        set((s) => ({ dataVersion: s.dataVersion + 1 }));
        void get().refreshStats();
      }
    };
    try {
      const final = await native.scanRoot(lib.id, rootId, onProgress);
      onProgress(final);
    } catch (e) {
      console.error("scan failed", e);
    } finally {
      if (get().library?.id === lib.id) {
        set((s) => {
          const scans = { ...s.scans };
          delete scans[rootId];
          return { scans, dataVersion: s.dataVersion + 1 };
        });
        await get().refreshStats();
      }
    }
  },

  async scanAll() {
    for (const r of get().stats?.roots ?? []) {
      if (!get().scans[r.id]) await get().scanRoot(r.id);
    }
  },

  cancelScan(rootId) {
    const lib = get().library;
    if (lib) void native.cancelScan(lib.id, rootId);
  },

  setSource: (source) => set({ source, selection: new Map(), anchorIndex: null }),
  setQuery: (query) => set({ query }),
  setView: (view) => set({ view }),
  setZoom: (z) => set({ zoom: Math.min(ZOOM_MAX, Math.max(ZOOM_MIN, z)) }),
  setSort(key) {
    const { sort } = get();
    set({ sort: sort.key === key ? { key, asc: !sort.asc } : { key, asc: key === "name" || key === "kind" } });
  },
  toggleInspector: () => set((s) => ({ inspectorOpen: !s.inspectorOpen })),

  select(item, index, mode, itemAt) {
    const { selection, anchorIndex } = get();
    if (mode === "toggle") {
      const next = new Map(selection);
      if (next.has(item.id)) next.delete(item.id);
      else next.set(item.id, item);
      set({ selection: next, anchorIndex: index });
    } else if (mode === "range" && anchorIndex !== null) {
      const [lo, hi] = anchorIndex < index ? [anchorIndex, index] : [index, anchorIndex];
      const next = new Map<number, FileItem>();
      for (let i = lo; i <= hi; i++) {
        const f = itemAt(i);
        if (f) next.set(f.id, f);
      }
      set({ selection: next });
    } else {
      set({ selection: new Map([[item.id, item]]), anchorIndex: index });
    }
  },
  selectItems: (items) => set({ selection: new Map(items.map((f) => [f.id, f])) }),
  clearSelection: () => set({ selection: new Map(), anchorIndex: null }),
  toggleTagExpanded(id) {
    const next = new Set(get().expandedTags);
    if (next.has(id)) next.delete(id);
    else next.add(id);
    set({ expandedTags: next });
  },
}));

/** Map of tag id → itself plus all descendants (the closure the Rust core precomputes). */
export function useTagClosure(): Map<number, Set<number>> {
  const tags = useStore((s) => s.tags);
  return useMemo(() => {
    const children = new Map<number, number[]>();
    for (const t of tags) for (const p of t.parentIds) children.set(p, [...(children.get(p) ?? []), t.id]);
    const closure = new Map<number, Set<number>>();
    const walk = (id: number, acc: Set<number>) => {
      if (acc.has(id)) return; // cycle guard
      acc.add(id);
      for (const c of children.get(id) ?? []) walk(c, acc);
    };
    for (const t of tags) {
      const acc = new Set<number>();
      walk(t.id, acc);
      closure.set(t.id, acc);
    }
    return closure;
  }, [tags]);
}

/** True while any folder is being scanned. */
export function useScanSummary(): { active: boolean; scanned: number; added: number } {
  const scans = useStore((s) => s.scans);
  return useMemo(() => {
    const list = Object.values(scans).filter((p) => p.phase === "walking" || p.phase === "saving");
    return {
      active: list.length > 0,
      scanned: list.reduce((n, p) => n + p.scanned, 0),
      added: list.reduce((n, p) => n + p.added, 0),
    };
  }, [scans]);
}
