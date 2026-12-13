import { useEffect, useMemo, useRef, useState } from "react";
import {
  AlertTriangle, ChevronRight, ChevronsUpDown, Clock, CloudOff, Ellipsis, FileText, Film, Folder, FolderCog,
  HardDrive, Image, LayoutGrid, Loader, Music, Plus, Tag as TagIcon,
} from "lucide-react";
import { useStore } from "../store";
import type { FileKind, RootInfo, Source, Tag } from "../lib/types";
import { tagColorVar } from "./Thumb";

const same = (a: Source, b: Source) => JSON.stringify(a) === JSON.stringify(b);

type IconType = React.ComponentType<{ className?: string; style?: React.CSSProperties }>;

export function Sidebar({ onSwitchLibrary }: { onSwitchLibrary: () => void }) {
  const {
    library, isDemo, demoFiles, stats, tags, collections, source, setSource, expandedTags, toggleTagExpanded,
    addFolders,
  } = useStore();

  const counts = useMemo(() => {
    if (!isDemo) {
      return {
        total: stats?.total ?? 0,
        untagged: stats?.untagged ?? 0,
        missing: stats?.missing ?? 0,
        byKind: new Map(Object.entries(stats?.byKind ?? {})) as Map<string, number>,
      };
    }
    const byKind = new Map<string, number>();
    let untagged = 0;
    let missing = 0;
    for (const f of demoFiles) {
      byKind.set(f.kind, (byKind.get(f.kind) ?? 0) + 1);
      if (!f.tagIds.length) untagged++;
      if (f.status !== "ok") missing++;
    }
    return { total: demoFiles.length, untagged, missing, byKind };
  }, [isDemo, stats, demoFiles]);

  const roots = stats?.roots ?? [];
  const tagRoots = tags.filter((t) => t.parentIds.length === 0);

  function row(props: { icon: IconType; label: string; source: Source; count?: number; iconColor?: string; key?: string | number }) {
    const active = same(source, props.source);
    const Icon = props.icon;
    return (
      <button
        key={props.key ?? props.label}
        onClick={() => setSource(props.source)}
        aria-current={active ? "page" : undefined}
        className={`flex h-7 w-full items-center gap-2 rounded-md px-2 text-left text-[13px] ${active ? "bg-fill-3" : "hover:bg-fill"}`}
      >
        <Icon className="h-4 w-4 shrink-0" style={{ color: props.iconColor ?? "var(--accent)" }} />
        <span className="flex-1 truncate">{props.label}</span>
        {props.count !== undefined && <span className="text-[11px] text-label-2 tabular-nums">{props.count.toLocaleString()}</span>}
      </button>
    );
  }

  function kindRow(kind: FileKind, label: string, icon: IconType) {
    const n = counts.byKind.get(kind);
    return n ? row({ icon, label, count: n, source: { type: "kind", kind } }) : null;
  }

  function tagRow(tag: Tag, depth: number, trail: Set<number>): React.ReactNode {
    const children = tags.filter((t) => t.parentIds.includes(tag.id) && !trail.has(t.id));
    const open = expandedTags.has(tag.id);
    const src: Source = { type: "tag", id: tag.id };
    const active = same(source, src);
    const nextTrail = new Set(trail).add(tag.id);
    return (
      <div key={tag.id}>
        <div
          className={`flex h-7 items-center rounded-md pr-2 ${active ? "bg-fill-3" : "hover:bg-fill"}`}
          style={{ paddingLeft: 4 + depth * 14 }}
        >
          <button
            aria-label={open ? "Collapse" : "Expand"}
            onClick={() => toggleTagExpanded(tag.id)}
            className={`flex h-5 w-4 items-center justify-center text-label-2 ${children.length ? "" : "invisible"}`}
          >
            <ChevronRight className={`h-3 w-3 transition-transform duration-150 ${open ? "rotate-90" : ""}`} />
          </button>
          <button onClick={() => setSource(src)} className="flex flex-1 items-center gap-2 truncate pl-1 text-left text-[13px]">
            <span className="h-2.5 w-2.5 shrink-0 rounded-full" style={{ background: tagColorVar(tag.color) }} />
            <span className="truncate">{tag.name}</span>
          </button>
        </div>
        {open && children.map((c) => tagRow(c, depth + 1, nextTrail))}
      </div>
    );
  }

  return (
    <aside className="sidebar-material flex h-full w-[232px] shrink-0 flex-col border-r border-separator">
      {/* Space for the traffic lights; draggable like a title bar */}
      <div data-tauri-drag-region className="h-[52px] shrink-0" />

      <nav className="scroll-area flex-1 overflow-y-auto px-2.5 pb-3" aria-label="Sources">
        <Section title="Library">
          {row({ icon: LayoutGrid, label: "All Items", count: counts.total, source: { type: "all" } })}
          {row({ icon: Clock, label: "Recently Added", source: { type: "recent" } })}
          {row({ icon: TagIcon, label: "Untagged", count: counts.untagged, source: { type: "untagged" } })}
          {counts.missing > 0 &&
            row({ icon: AlertTriangle, label: "Missing & Offline", count: counts.missing, source: { type: "missing" }, iconColor: "var(--sys-orange)" })}
        </Section>

        {!isDemo && (
          <Section
            title="Locations"
            action={
              <button onClick={() => void addFolders()} title="Add Folder…" aria-label="Add Folder"
                      className="flex h-5 w-5 items-center justify-center rounded text-label-2 hover:bg-fill-2 hover:text-label">
                <Plus className="h-3.5 w-3.5" />
              </button>
            }
          >
            {roots.length === 0 && (
              <button onClick={() => void addFolders()}
                      className="flex h-7 items-center gap-2 rounded-md px-2 text-left text-[13px] text-label-2 hover:bg-fill">
                <Plus className="h-4 w-4" /> Add Folder…
              </button>
            )}
            {roots.map((r) => <RootRow key={r.id} root={r} />)}
          </Section>
        )}

        {counts.total > 0 && (
          <Section title="Kinds">
            {kindRow("image", "Images", Image)}
            {kindRow("video", "Movies", Film)}
            {kindRow("pdf", "PDFs", FileText)}
            {kindRow("document", "Documents", FileText)}
            {kindRow("audio", "Audio", Music)}
          </Section>
        )}

        {collections.length > 0 && (
          <Section title="Collections">
            {collections.map((c) =>
              row({ key: c.id, icon: c.kind === "smart" ? FolderCog : Folder, label: c.name, source: { type: "collection", id: c.id } }),
            )}
          </Section>
        )}

        {tags.length > 0 && <Section title="Tags">{tagRoots.map((t) => tagRow(t, 0, new Set()))}</Section>}
      </nav>

      <button
        onClick={onSwitchLibrary}
        className="mx-2.5 mb-2.5 flex items-center gap-2 rounded-lg px-2 py-1.5 text-left hover:bg-fill-2 active:bg-fill-3"
        title="Switch Library"
      >
        <div className="flex h-6 w-6 shrink-0 items-center justify-center rounded-md bg-accent text-[11px] font-semibold text-white">
          {library?.name.slice(0, 1).toUpperCase()}
        </div>
        <div className="min-w-0 flex-1 truncate text-[12px] font-medium">{library?.name}</div>
        <ChevronsUpDown className="h-3.5 w-3.5 text-label-2" />
      </button>
    </aside>
  );
}

function RootRow({ root }: { root: RootInfo }) {
  const { source, setSource, scans, scanRoot, cancelScan, removeRoot } = useStore();
  const [menu, setMenu] = useState(false);
  const scan = scans[root.id];
  const scanning = scan && (scan.phase === "walking" || scan.phase === "saving");
  const offline = root.status !== "online";
  const src: Source = { type: "root", id: root.id };
  const active = same(source, src);
  const Icon = offline ? CloudOff : root.isRemovable ? HardDrive : Folder;

  return (
    <div className={`group relative flex h-7 items-center rounded-md ${active ? "bg-fill-3" : "hover:bg-fill"}`}>
      <button
        onClick={() => setSource(src)}
        title={offline ? `${root.path} (not connected)` : root.path}
        className="flex min-w-0 flex-1 items-center gap-2 px-2 text-left text-[13px]"
      >
        <Icon className="h-4 w-4 shrink-0" style={{ color: offline ? "var(--label-3)" : "var(--accent)" }} />
        <span className={`truncate ${offline ? "text-label-2" : ""}`}>{root.name}</span>
      </button>
      <span className="pr-2 text-[11px] text-label-2 tabular-nums group-hover:hidden">
        {scanning ? (
          <span className="flex items-center gap-1">
            <Loader className="h-3 w-3 animate-spin" />
            {scan.scanned.toLocaleString()}
          </span>
        ) : (
          root.fileCount.toLocaleString()
        )}
      </span>
      <button
        aria-label={`Options for ${root.name}`}
        aria-haspopup="menu"
        onClick={() => setMenu(true)}
        className="mr-1 hidden h-5 w-5 items-center justify-center rounded text-label-2 group-hover:flex hover:bg-fill-2"
      >
        <Ellipsis className="h-3.5 w-3.5" />
      </button>
      {menu && (
        <Menu onClose={() => setMenu(false)}>
          {scanning ? (
            <MenuItem onClick={() => cancelScan(root.id)}>Stop Scanning</MenuItem>
          ) : (
            <MenuItem onClick={() => void scanRoot(root.id)}>Rescan</MenuItem>
          )}
          <div className="my-1 h-px bg-separator" />
          <MenuItem destructive onClick={() => void removeRoot(root)}>Remove from Library…</MenuItem>
        </Menu>
      )}
    </div>
  );
}

function Menu({ onClose, children }: { onClose: () => void; children: React.ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const down = (e: MouseEvent) => ref.current && !ref.current.contains(e.target as Node) && onClose();
    const key = (e: KeyboardEvent) => e.key === "Escape" && onClose();
    window.addEventListener("mousedown", down);
    window.addEventListener("keydown", key);
    return () => {
      window.removeEventListener("mousedown", down);
      window.removeEventListener("keydown", key);
    };
  }, [onClose]);
  return (
    <div ref={ref} role="menu" onClick={onClose}
         className="glass animate-pop-in absolute top-7 right-0 z-30 w-52 rounded-xl p-1 text-[13px]">
      {children}
    </div>
  );
}

function MenuItem({ onClick, children, destructive }: { onClick: () => void; children: React.ReactNode; destructive?: boolean }) {
  return (
    <button role="menuitem" onClick={onClick}
            className={`flex w-full rounded-md px-2.5 py-1 text-left hover:bg-accent hover:text-white ${destructive ? "text-[var(--sys-red)]" : ""}`}>
      {children}
    </button>
  );
}

function Section({ title, action, children }: { title: string; action?: React.ReactNode; children: React.ReactNode }) {
  return (
    <div className="mb-3">
      <div className="flex items-center justify-between px-2 pt-1 pb-1">
        <h2 className="text-[11px] font-semibold text-label-2">{title}</h2>
        {action}
      </div>
      <div className="flex flex-col gap-px">{children}</div>
    </div>
  );
}
