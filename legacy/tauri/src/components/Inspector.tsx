import { Plus, Star } from "lucide-react";
import { useStore } from "../store";
import type { FileItem, Tag } from "../lib/types";
import { formatBytes, formatDate, formatDuration, KIND_LABEL } from "../lib/format";
import { Thumb, tagColorVar } from "./Thumb";

export function Inspector() {
  const { selection, tags } = useStore();
  const selected = [...selection.values()];
  const tagById = new Map(tags.map((t) => [t.id, t]));

  return (
    <aside className="flex h-full w-[288px] shrink-0 flex-col border-l border-separator bg-content-2" aria-label="Inspector">
      <div data-tauri-drag-region className="h-[52px] shrink-0" />
      <div className="scroll-area flex-1 overflow-y-auto px-4 pb-6">
        {selected.length === 0 && <Empty />}
        {selected.length === 1 && <Single file={selected[0]!} tagById={tagById} />}
        {selected.length > 1 && <Multiple files={selected} />}
      </div>
    </aside>
  );
}

function Empty() {
  return (
    <div className="flex h-full items-center justify-center pb-16 text-[13px] text-label-3">No Selection</div>
  );
}

function Multiple({ files }: { files: FileItem[] }) {
  const total = files.reduce((s, f) => s + f.size, 0);
  return (
    <div className="animate-pop-in">
      <div className="relative mx-auto mt-2 mb-4 h-[200px] w-[220px]">
        {files.slice(0, 3).reverse().map((f, i, arr) => (
          <div key={f.id} className="absolute inset-0 flex items-center justify-center"
               style={{ transform: `rotate(${(i - (arr.length - 1)) * -5}deg) translateY(${(arr.length - 1 - i) * -4}px)` }}>
            <Thumb file={f} box={180} rounded={8} />
          </div>
        ))}
      </div>
      <h2 className="text-center text-[15px] font-semibold">{files.length} Items</h2>
      <p className="text-center text-[12px] text-label-2">{formatBytes(total)}</p>
    </div>
  );
}

function Single({ file, tagById }: { file: FileItem; tagById: Map<number, Tag> }) {
  return (
    <div key={file.id} className="animate-pop-in">
      <div className="mt-1 mb-4 flex justify-center">
        <Thumb file={file} box={248} rounded={10} />
      </div>

      <h2 className="text-[15px] leading-snug font-semibold break-words select-text">{file.name}</h2>
      <p className="mb-3 text-[12px] text-label-2">{KIND_LABEL[file.kind]} · {formatBytes(file.size)}</p>

      {file.status !== "ok" && (
        <div className="mb-3 rounded-lg px-3 py-2 text-[12px]"
             style={{ background: "color-mix(in srgb, var(--sys-orange) 14%, transparent)" }}>
          {file.status === "offline"
            ? "This file is on a drive that isn't connected. Its tags and info are kept."
            : "This file can't be found. If it was moved within this folder, the next scan relinks it automatically."}
        </div>
      )}

      <Group title="Tags">
        <div className="flex flex-wrap gap-1.5">
          {file.tagIds.map((id) => {
            const t = tagById.get(id);
            return t ? <TagChip key={id} tag={t} /> : null;
          })}
          <button className="flex h-6 items-center gap-1 rounded-full border border-dashed border-label-3 px-2 text-[12px] text-label-2 hover:border-accent hover:text-accent"
                  title="Add Tag (T)">
            <Plus className="h-3 w-3" /> Add
          </button>
        </div>
      </Group>

      <Group title="Rating">
        <div className="flex gap-0.5" aria-label={`Rating: ${file.rating} of 5`}>
          {[1, 2, 3, 4, 5].map((n) => (
            <Star key={n} className="h-4 w-4"
                  style={{ color: n <= file.rating ? "var(--sys-yellow)" : "var(--label-3)" }}
                  fill={n <= file.rating ? "currentColor" : "none"} />
          ))}
        </div>
      </Group>

      <Group title="Information">
        <dl className="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1.5 text-[12px]">
          <Info label="Modified" value={formatDate(file.mtime)} />
          <Info label="Added" value={formatDate(file.addedAt)} />
          {file.width && file.height && <Info label="Dimensions" value={`${file.width} × ${file.height}`} />}
          {file.durationMs && <Info label="Duration" value={formatDuration(file.durationMs)} />}
          <Info label="Where" value={file.path.slice(0, file.path.lastIndexOf("/"))} mono />
        </dl>
      </Group>
    </div>
  );
}

function TagChip({ tag }: { tag: Tag }) {
  const c = tagColorVar(tag.color);
  return (
    <span className="flex h-6 items-center gap-1.5 rounded-full px-2.5 text-[12px] font-medium"
          style={{ background: `color-mix(in srgb, ${c} 16%, transparent)`, color: `color-mix(in srgb, ${c} 75%, var(--label))` }}>
      <span className="h-2 w-2 rounded-full" style={{ background: c }} />
      {tag.name}
    </span>
  );
}

function Group({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <section className="border-t border-separator py-3">
      <h3 className="mb-2 text-[11px] font-semibold text-label-2">{title}</h3>
      {children}
    </section>
  );
}

function Info({ label, value, mono }: { label: string; value: string; mono?: boolean }) {
  return (
    <>
      <dt className="text-label-2">{label}</dt>
      <dd className={`min-w-0 break-words select-text ${mono ? "font-mono text-[11px]" : ""}`}>{value}</dd>
    </>
  );
}
