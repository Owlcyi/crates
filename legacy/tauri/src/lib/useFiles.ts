// A virtual list of files backed either by demo data (browser preview) or by
// paged queries to the Rust core. Views only see `FileWindow`.

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useStore, useTagClosure } from "../store";
import { native, rowToItem } from "./api";
import type { FileItem, SortKey } from "./types";

export interface FileWindow {
  total: number;
  /** Undefined while that index's page is still loading. */
  get(index: number): FileItem | undefined;
  /** Ask for indices [start, end] to be loaded. Cheap to call repeatedly. */
  ensure(start: number, end: number): void;
  /** True until the first page of a new query arrives. */
  loading: boolean;
}

const PAGE = 300;

export function useFiles(): FileWindow {
  const isDemo = useStore((s) => s.isDemo);
  const demo = useDemoWindow(isDemo);
  const real = useNativeWindow(!isDemo);
  return isDemo ? demo : real;
}

function useDebounced<T>(value: T, ms: number): T {
  const [v, setV] = useState(value);
  useEffect(() => {
    const t = setTimeout(() => setV(value), ms);
    return () => clearTimeout(t);
  }, [value, ms]);
  return v;
}

// ------------------------------------------------------------------ native

interface Cache {
  key: string;
  pages: Map<number, FileItem[]>;
  inflight: Set<number>;
}

function useNativeWindow(enabled: boolean): FileWindow {
  const library = useStore((s) => s.library);
  const source = useStore((s) => s.source);
  const sort = useStore((s) => s.sort);
  const dataVersion = useStore((s) => s.dataVersion);
  const query = useDebounced(useStore((s) => s.query), 120);

  const key = enabled && library ? JSON.stringify([library.id, source, query, sort]) : "";
  const cache = useRef<Cache>({ key: "", pages: new Map(), inflight: new Set() });
  const [total, setTotal] = useState(0);
  const [loading, setLoading] = useState(true);
  // Incremented whenever a page lands, so the returned window identity changes.
  const [revision, setRevision] = useState(0);

  const fetchPage = useCallback(
    (page: number, force = false) => {
      const c = cache.current;
      if (!library || !c.key || c.inflight.has(page) || (!force && c.pages.has(page))) return;
      c.inflight.add(page);
      native
        .listFiles(library.id, {
          source, text: query, sort: sort.key as SortKey, ascending: sort.asc, offset: page * PAGE, limit: PAGE,
        })
        .then((res) => {
          if (cache.current !== c) return; // a newer query replaced this one
          c.pages.set(page, res.items.map(rowToItem));
          setTotal(res.total);
          setLoading(false);
          setRevision((r) => r + 1);
        })
        .catch((e) => console.error("listFiles failed", e))
        .finally(() => c.inflight.delete(page));
    },
    // `key` captures library, source, query and sort.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [key],
  );

  // New query: start from an empty cache and load the first page.
  useEffect(() => {
    cache.current = { key, pages: new Map(), inflight: new Set() };
    setTotal(0);
    setLoading(true);
    if (key) fetchPage(0);
  }, [key, fetchPage]);

  // Contents changed (e.g. scan progress): refetch the pages already shown, in place.
  const seenVersion = useRef(dataVersion);
  useEffect(() => {
    if (seenVersion.current === dataVersion) return;
    seenVersion.current = dataVersion;
    const loaded = [...cache.current.pages.keys()];
    for (const p of loaded.length ? loaded : [0]) fetchPage(p, true);
  }, [dataVersion, fetchPage]);

  return useMemo<FileWindow>(() => {
    const pages = cache.current.pages;
    return {
      total,
      loading: !!key && loading,
      get: (i) => pages.get(Math.floor(i / PAGE))?.[i % PAGE],
      ensure(start, end) {
        if (total === 0) return;
        const last = Math.min(total - 1, end);
        for (let p = Math.floor(Math.max(0, start) / PAGE); p <= Math.floor(last / PAGE); p++) fetchPage(p);
      },
    };
    // `revision` is the signal that cached pages changed.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [total, loading, key, fetchPage, revision]);
}

// ------------------------------------------------------------------ demo

const SMART: Record<number, (f: FileItem) => boolean> = {
  3: (f) => f.kind === "video" && f.size > 3e8,
  4: (f) => f.kind === "image" && f.rating === 0,
  5: (f) => f.mtime > Date.UTC(2026, 11, 6),
};

function useDemoWindow(enabled: boolean): FileWindow {
  const files = useStore((s) => s.demoFiles);
  const tags = useStore((s) => s.tags);
  const source = useStore((s) => s.source);
  const query = useStore((s) => s.query);
  const sort = useStore((s) => s.sort);
  const closure = useTagClosure();

  const list = useMemo(() => {
    if (!enabled) return [];
    let out = files;
    switch (source.type) {
      case "recent": {
        const cutoff = Date.UTC(2026, 11, 13) - 30 * 864e5;
        out = out.filter((f) => f.addedAt >= cutoff);
        break;
      }
      case "untagged":
        out = out.filter((f) => f.tagIds.length === 0);
        break;
      case "missing":
        out = out.filter((f) => f.status !== "ok");
        break;
      case "kind":
        out = out.filter((f) => f.kind === source.kind);
        break;
      case "tag": {
        const ids = closure.get(source.id) ?? new Set([source.id]);
        out = out.filter((f) => f.tagIds.some((t) => ids.has(t)));
        break;
      }
      case "collection": {
        const rule = SMART[source.id];
        out = rule ? out.filter(rule) : out.filter((f) => (f.seed ?? 0) % 7 === source.id % 7);
        break;
      }
      case "root":
      case "all":
        break;
    }

    const q = query.trim().toLowerCase();
    if (q) {
      // "#name" matches files tagged with any tag whose name contains it, or any descendant of one.
      const predicates = q.split(/\s+/).map((term): ((f: FileItem) => boolean) => {
        if (!term.startsWith("#")) {
          return (f) => f.name.toLowerCase().includes(term) || f.ext === term || f.kind === term;
        }
        const needle = term.slice(1);
        const ids = new Set<number>();
        for (const t of tags) {
          if (t.name.toLowerCase().includes(needle)) for (const d of closure.get(t.id) ?? []) ids.add(d);
        }
        return (f) => f.tagIds.some((t) => ids.has(t));
      });
      out = out.filter((f) => predicates.every((p) => p(f)));
    }

    const dir = sort.asc ? 1 : -1;
    const cmp: Record<SortKey, (a: FileItem, b: FileItem) => number> = {
      name: (a, b) => a.name.localeCompare(b.name, undefined, { numeric: true }),
      mtime: (a, b) => a.mtime - b.mtime,
      addedAt: (a, b) => a.addedAt - b.addedAt,
      size: (a, b) => a.size - b.size,
      kind: (a, b) => a.kind.localeCompare(b.kind) || a.name.localeCompare(b.name),
    };
    return [...out].sort((a, b) => dir * cmp[sort.key](a, b) || a.id - b.id);
  }, [enabled, files, tags, source, query, sort, closure]);

  return useMemo(
    () => ({ total: list.length, loading: false, get: (i: number) => list[i], ensure: () => {} }),
    [list],
  );
}
