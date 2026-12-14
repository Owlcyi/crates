import { useEffect, useRef } from "react";
import { useVirtualizer } from "@tanstack/react-virtual";
import { useStore } from "../store";
import type { FileItem } from "../lib/types";
import type { FileWindow } from "../lib/useFiles";
import { Thumb } from "./Thumb";
import { useElementWidth } from "./useElementWidth";

const PAD_X = 20;
const PAD_TOP = 60; // content scrolls under the floating toolbar
const GAP = 6;
const LABEL_H = 40;

export function selectionMode(e: React.MouseEvent): "replace" | "toggle" | "range" {
  return e.shiftKey ? "range" : e.metaKey ? "toggle" : "replace";
}

export function Grid({ win, onOpen }: { win: FileWindow; onOpen: (f: FileItem) => void }) {
  const zoom = useStore((s) => s.zoom);
  const selection = useStore((s) => s.selection);
  const select = useStore((s) => s.select);
  const clearSelection = useStore((s) => s.clearSelection);
  const scrollRef = useRef<HTMLDivElement>(null);
  const width = useElementWidth(scrollRef);

  const usable = Math.max(0, width - PAD_X * 2);
  const cols = Math.max(1, Math.floor((usable + GAP) / (zoom + GAP)));
  const cellW = (usable - GAP * (cols - 1)) / cols;
  const box = Math.max(40, Math.floor(cellW - 16));
  const rowH = box + 12 + LABEL_H;
  const rows = Math.ceil(win.total / cols);

  const virt = useVirtualizer({
    count: rows,
    getScrollElement: () => scrollRef.current,
    estimateSize: () => rowH,
    overscan: 4,
    paddingStart: PAD_TOP,
    paddingEnd: 24,
  });
  useEffect(() => virt.measure(), [rowH, virt]);

  const items = virt.getVirtualItems();
  const firstRow = items[0]?.index ?? 0;
  const lastRow = items[items.length - 1]?.index ?? 0;
  useEffect(() => {
    win.ensure(firstRow * cols, (lastRow + 1) * cols - 1);
  }, [win, firstRow, lastRow, cols]);

  return (
    <div
      ref={scrollRef}
      className="scroll-area h-full overflow-y-auto"
      onMouseDown={(e) => e.target === e.currentTarget && clearSelection()}
      role="grid"
      aria-label="Files"
      aria-multiselectable
      aria-rowcount={rows}
    >
      <div style={{ height: virt.getTotalSize(), position: "relative" }} onMouseDown={(e) => e.target === e.currentTarget && clearSelection()}>
        {items.map((vr) => (
          <div
            key={vr.key}
            role="row"
            className="absolute flex"
            style={{ top: vr.start, left: PAD_X, right: PAD_X, height: rowH, gap: GAP }}
          >
            {Array.from({ length: Math.min(cols, win.total - vr.index * cols) }, (_, c) => {
              const index = vr.index * cols + c;
              const f = win.get(index);
              if (!f) return <Skeleton key={`s${index}`} width={cellW} box={box} />;
              const selected = selection.has(f.id);
              return (
                <div
                  key={f.id}
                  role="gridcell"
                  aria-selected={selected}
                  onMouseDown={(e) => { e.stopPropagation(); select(f, index, selectionMode(e), win.get); }}
                  onDoubleClick={() => onOpen(f)}
                  className="flex flex-col items-center"
                  style={{ width: cellW }}
                >
                  <div className={`rounded-xl p-2 transition-colors ${selected ? "bg-fill-3" : ""}`}>
                    <Thumb file={f} box={box} />
                  </div>
                  <div className="mt-1 flex w-full justify-center px-1">
                    <span
                      className={`line-clamp-2 rounded-[5px] px-1.5 py-px text-center text-[12px] leading-[16px] break-all ${
                        selected ? "bg-accent text-white" : ""}`}
                      title={f.name}
                    >
                      {f.name}
                    </span>
                  </div>
                </div>
              );
            })}
          </div>
        ))}
      </div>
    </div>
  );
}

function Skeleton({ width, box }: { width: number; box: number }) {
  return (
    <div className="flex flex-col items-center" style={{ width }} aria-hidden>
      <div className="p-2">
        <div className="rounded-md bg-fill" style={{ width: box, height: box * 0.75, marginTop: box * 0.125 }} />
      </div>
      <div className="mt-2 h-2.5 w-2/3 rounded-full bg-fill" />
    </div>
  );
}
