import { useEffect, useRef } from "react";
import { useVirtualizer } from "@tanstack/react-virtual";
import { ChevronDown, ChevronUp } from "lucide-react";
import { useStore } from "../store";
import type { FileItem, SortKey } from "../lib/types";
import type { FileWindow } from "../lib/useFiles";
import { formatBytes, formatShortDate, KIND_LABEL } from "../lib/format";
import { Thumb, tagColorVar } from "./Thumb";
import { selectionMode } from "./Grid";

const ROW_H = 26;
const COLS = "minmax(240px, 3fr) 150px 90px 130px minmax(120px, 1.4fr)";

export function ListView({ win, onOpen }: { win: FileWindow; onOpen: (f: FileItem) => void }) {
  const { selection, select, clearSelection, sort, setSort, tags } = useStore();
  const scrollRef = useRef<HTMLDivElement>(null);
  const tagById = new Map(tags.map((t) => [t.id, t]));

  const virt = useVirtualizer({
    count: win.total,
    getScrollElement: () => scrollRef.current,
    estimateSize: () => ROW_H,
    overscan: 12,
    paddingStart: 52 + 28,
    paddingEnd: 16,
  });
  const visible = virt.getVirtualItems();
  const first = visible[0]?.index ?? 0;
  const last = visible[visible.length - 1]?.index ?? 0;
  useEffect(() => win.ensure(first, last), [win, first, last]);

  const Header = ({ k, label, right }: { k: SortKey; label: string; right?: boolean }) => (
    <button
      onClick={() => setSort(k)}
      className={`flex items-center gap-1 border-l border-separator px-2 first:border-l-0 hover:bg-fill ${right ? "justify-end" : ""}`}
    >
      <span className={sort.key === k ? "font-semibold text-label" : ""}>{label}</span>
      {sort.key === k && (sort.asc ? <ChevronUp className="h-3 w-3" /> : <ChevronDown className="h-3 w-3" />)}
    </button>
  );

  return (
    <div ref={scrollRef} className="scroll-area h-full overflow-auto" role="table" aria-label="Files">
      <div
        className="sticky top-[52px] z-10 grid h-7 border-b border-separator bg-content/90 text-[11px] text-label-2 backdrop-blur-xl"
        style={{ gridTemplateColumns: COLS, marginBottom: -28 }}
        role="row"
      >
        <Header k="name" label="Name" />
        <Header k="mtime" label="Date Modified" />
        <Header k="size" label="Size" right />
        <Header k="kind" label="Kind" />
        <div className="flex items-center border-l border-separator px-2">Tags</div>
      </div>
      <div style={{ height: virt.getTotalSize(), position: "relative" }} onMouseDown={(e) => e.target === e.currentTarget && clearSelection()}>
        {visible.map((vr) => {
          const f = win.get(vr.index);
          if (!f) {
            return (
              <div key={`s${vr.index}`} className="absolute inset-x-2 flex items-center gap-2 px-2"
                   style={{ top: vr.start, height: ROW_H }} aria-hidden>
                <div className="h-[18px] w-[18px] rounded bg-fill" />
                <div className="h-2.5 w-48 rounded-full bg-fill" />
              </div>
            );
          }
          const selected = selection.has(f.id);
          return (
            <div
              key={f.id}
              role="row"
              aria-selected={selected}
              onMouseDown={(e) => select(f, vr.index, selectionMode(e), win.get)}
              onDoubleClick={() => onOpen(f)}
              className={`absolute inset-x-2 grid items-center rounded-md text-[13px] ${
                selected ? "bg-accent text-white" : vr.index % 2 ? "bg-fill" : ""}`}
              style={{ top: vr.start, height: ROW_H, gridTemplateColumns: COLS }}
            >
              <div className="flex min-w-0 items-center gap-2 px-2">
                <Thumb file={f} box={18} rounded={2} />
                <span className={`truncate ${f.status !== "ok" && !selected ? "text-label-2" : ""}`}>{f.name}</span>
              </div>
              <div className={`truncate px-2 tabular-nums ${selected ? "" : "text-label-2"}`}>{formatShortDate(f.mtime)}</div>
              <div className={`truncate px-2 text-right tabular-nums ${selected ? "" : "text-label-2"}`}>{formatBytes(f.size)}</div>
              <div className={`truncate px-2 ${selected ? "" : "text-label-2"}`}>{KIND_LABEL[f.kind]}</div>
              <div className="flex min-w-0 items-center gap-1 overflow-hidden px-2">
                {f.tagIds.map((id) => {
                  const t = tagById.get(id);
                  return t ? (
                    <span key={id} className="flex shrink-0 items-center gap-1 text-[12px]">
                      <span className="h-2 w-2 rounded-full ring-1 ring-white/60" style={{ background: tagColorVar(t.color) }} />
                      <span className={selected ? "" : "text-label-2"}>{t.name}</span>
                    </span>
                  ) : null;
                })}
              </div>
            </div>
          );
        })}
      </div>
    </div>
  );
}
