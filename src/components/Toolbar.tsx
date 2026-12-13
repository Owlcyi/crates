import { forwardRef, useEffect, useRef, useState } from "react";
import { ArrowDownWideNarrow, Check, LayoutGrid, List, PanelRight, Search, X } from "lucide-react";
import { useScanSummary, useStore, ZOOM_MAX, ZOOM_MIN } from "../store";
import type { SortKey } from "../lib/types";

const SORTS: { key: SortKey; label: string }[] = [
  { key: "name", label: "Name" },
  { key: "kind", label: "Kind" },
  { key: "mtime", label: "Date Modified" },
  { key: "addedAt", label: "Date Added" },
  { key: "size", label: "Size" },
];

interface Props {
  title: string;
  count: number;
}

export const Toolbar = forwardRef<HTMLInputElement, Props>(function Toolbar({ title, count }, searchRef) {
  const { view, setView, zoom, setZoom, query, setQuery, inspectorOpen, toggleInspector } = useStore();
  const scan = useScanSummary();

  return (
    <header
      data-tauri-drag-region
      className="pointer-events-none absolute inset-x-0 top-0 z-20 flex h-[52px] items-center gap-3 px-3"
    >
      {/* Scroll-edge effect: content fades under the toolbar */}
      <div className="absolute inset-0 -z-10 bg-gradient-to-b from-content via-content/85 to-transparent" />

      <div data-tauri-drag-region className="pointer-events-auto min-w-0 flex-1 pl-2">
        <h1 data-tauri-drag-region className="truncate text-[15px] leading-tight font-semibold">{title}</h1>
        <p data-tauri-drag-region className="text-[11px] leading-tight text-label-2 tabular-nums">
          {count.toLocaleString()} {count === 1 ? "item" : "items"}
          {scan.active && <> · Indexing… {scan.scanned.toLocaleString()} found</>}
        </p>
      </div>

      <div className="pointer-events-auto flex items-center gap-2">
        {view === "grid" && (
          <div className="glass hidden h-8 items-center rounded-full px-3 md:flex" title="Thumbnail Size">
            <input
              type="range" min={ZOOM_MIN} max={ZOOM_MAX} value={zoom}
              onChange={(e) => setZoom(Number(e.target.value))}
              aria-label="Thumbnail size"
              className="h-1 w-24 cursor-default accent-[var(--accent)]"
            />
          </div>
        )}

        <div className="glass flex h-8 items-center rounded-full p-0.5" role="radiogroup" aria-label="View">
          <Seg active={view === "grid"} onClick={() => setView("grid")} label="Grid (⌘1)"><LayoutGrid className="h-4 w-4" /></Seg>
          <Seg active={view === "list"} onClick={() => setView("list")} label="List (⌘2)"><List className="h-4 w-4" /></Seg>
        </div>

        <SortMenu />

        <label className="glass flex h-8 w-[220px] items-center gap-1.5 rounded-full px-3 focus-within:ring-2 focus-within:ring-[color-mix(in_srgb,var(--accent)_45%,transparent)]">
          <Search className="h-3.5 w-3.5 shrink-0 text-label-2" />
          <input
            ref={searchRef}
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => e.key === "Escape" && (setQuery(""), e.currentTarget.blur())}
            placeholder="Search  ·  #tag"
            spellCheck={false}
            className="w-full bg-transparent text-[13px] outline-none placeholder:text-label-3"
          />
          {query && (
            <button aria-label="Clear search" onClick={() => setQuery("")}
                    className="flex h-4 w-4 items-center justify-center rounded-full bg-label-3 text-content">
              <X className="h-2.5 w-2.5" strokeWidth={3} />
            </button>
          )}
        </label>

        <button
          onClick={toggleInspector}
          title="Inspector (⌥⌘I)"
          aria-pressed={inspectorOpen}
          className={`glass flex h-8 w-8 items-center justify-center rounded-full ${inspectorOpen ? "text-accent" : "text-label-2"}`}
        >
          <PanelRight className="h-4 w-4" />
        </button>
      </div>
    </header>
  );
});

function Seg(props: { active: boolean; onClick: () => void; label: string; children: React.ReactNode }) {
  return (
    <button
      role="radio" aria-checked={props.active} title={props.label} onClick={props.onClick}
      className={`flex h-7 w-9 items-center justify-center rounded-full transition-colors ${
        props.active ? "bg-fill-3 text-label" : "text-label-2 hover:text-label"}`}
    >
      {props.children}
    </button>
  );
}

function SortMenu() {
  const { sort, setSort } = useStore();
  const [open, setOpen] = useState(false);
  const ref = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!open) return;
    const close = (e: MouseEvent) => ref.current && !ref.current.contains(e.target as Node) && setOpen(false);
    const esc = (e: KeyboardEvent) => e.key === "Escape" && setOpen(false);
    window.addEventListener("mousedown", close);
    window.addEventListener("keydown", esc);
    return () => {
      window.removeEventListener("mousedown", close);
      window.removeEventListener("keydown", esc);
    };
  }, [open]);

  return (
    <div ref={ref} className="relative">
      <button
        onClick={() => setOpen((o) => !o)}
        title="Sort By"
        aria-haspopup="menu"
        aria-expanded={open}
        className="glass flex h-8 w-8 items-center justify-center rounded-full text-label-2 hover:text-label"
      >
        <ArrowDownWideNarrow className="h-4 w-4" />
      </button>
      {open && (
        <div role="menu"
             className="glass animate-pop-in absolute right-0 mt-1.5 w-48 rounded-xl p-1 text-[13px]">
          <div className="px-2.5 pt-1 pb-0.5 text-[11px] font-semibold text-label-2">Sort By</div>
          {SORTS.map((s) => (
            <button
              key={s.key} role="menuitemradio" aria-checked={sort.key === s.key}
              onClick={() => { setSort(s.key); setOpen(false); }}
              className="flex w-full items-center gap-2 rounded-md px-2.5 py-1 text-left hover:bg-accent hover:text-white"
            >
              <Check className={`h-3.5 w-3.5 ${sort.key === s.key ? "" : "invisible"}`} />
              <span className="flex-1">{s.label}</span>
              {sort.key === s.key && <span className="text-[11px] opacity-70">{sort.asc ? "Ascending" : "Descending"}</span>}
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
