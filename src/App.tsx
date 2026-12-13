import { useEffect, useRef } from "react";
import { FolderPlus, Loader, SearchX } from "lucide-react";
import { useScanSummary, useStore } from "./store";
import { useFiles, type FileWindow } from "./lib/useFiles";
import type { FileItem, Source } from "./lib/types";
import { Sidebar } from "./components/Sidebar";
import { Toolbar } from "./components/Toolbar";
import { Grid } from "./components/Grid";
import { ListView } from "./components/ListView";
import { Inspector } from "./components/Inspector";
import { Welcome } from "./components/Welcome";

const KIND_TITLES: Record<string, string> = {
  image: "Images", video: "Movies", pdf: "PDFs", audio: "Audio", document: "Documents",
};

function sourceTitle(source: Source, s: ReturnType<typeof useStore.getState>): string {
  switch (source.type) {
    case "all": return "All Items";
    case "recent": return "Recently Added";
    case "untagged": return "Untagged";
    case "missing": return "Missing & Offline";
    case "kind": return KIND_TITLES[source.kind] ?? source.kind;
    case "root": return s.stats?.roots.find((r) => r.id === source.id)?.name ?? "Folder";
    case "tag": return s.tags.find((t) => t.id === source.id)?.name ?? "Tag";
    case "collection": return s.collections.find((c) => c.id === source.id)?.name ?? "Collection";
  }
}

export default function App() {
  const state = useStore();
  const { library, setLibrary, view, inspectorOpen, isDemo, stats, demoFiles } = state;
  const win = useFiles();
  const searchRef = useRef<HTMLInputElement>(null);
  const scan = useScanSummary();

  useKeyboard(win, searchRef);

  if (!library) return <Welcome onOpen={setLibrary} />;

  const libraryEmpty = isDemo ? demoFiles.length === 0 : stats !== null && stats.total === 0;
  const hasRoots = (stats?.roots.length ?? 0) > 0;

  const open = (f: FileItem) => {
    // M6: open with the default app / QuickLook.
    console.info("open", f.path);
  };

  let body: React.ReactNode;
  if (libraryEmpty && scan.active) body = <Indexing found={scan.scanned} />;
  else if (libraryEmpty) body = <EmptyLibrary canAdd={!isDemo} hasRoots={hasRoots} />;
  else if (!win.loading && win.total === 0) body = <NoResults />;
  else if (view === "grid") body = <Grid win={win} onOpen={open} />;
  else body = <ListView win={win} onOpen={open} />;

  return (
    <div className="flex h-full">
      <Sidebar onSwitchLibrary={() => setLibrary(null)} />
      <main className="relative min-w-0 flex-1 bg-content">
        <Toolbar ref={searchRef} title={sourceTitle(state.source, state)} count={win.total} />
        {body}
      </main>
      {inspectorOpen && <Inspector />}
    </div>
  );
}

function EmptyLibrary({ canAdd, hasRoots }: { canAdd: boolean; hasRoots: boolean }) {
  const addFolders = useStore((s) => s.addFolders);
  return (
    <div className="flex h-full flex-col items-center justify-center gap-2 text-center">
      <FolderPlus className="mb-1 h-12 w-12 text-label-3" strokeWidth={1.25} />
      <h2 className="text-[17px] font-semibold">{hasRoots ? "No files found" : "Add a folder to get started"}</h2>
      <p className="max-w-[320px] text-[13px] text-label-2">
        {hasRoots
          ? "The folders in this library don't contain any files yet, or their drive isn't connected."
          : "Files are indexed where they are. Nothing is moved, copied or changed."}
      </p>
      {canAdd && (
        <button onClick={() => void addFolders()}
                className="mt-2 h-8 rounded-lg bg-accent px-4 text-[13px] font-medium text-white hover:brightness-110 active:brightness-95">
          Add Folder…
        </button>
      )}
    </div>
  );
}

function Indexing({ found }: { found: number }) {
  return (
    <div className="flex h-full flex-col items-center justify-center gap-2 text-center">
      <Loader className="mb-1 h-8 w-8 animate-spin text-label-3" />
      <h2 className="text-[15px] font-semibold">Indexing…</h2>
      <p className="text-[13px] text-label-2 tabular-nums">{found.toLocaleString()} files found</p>
    </div>
  );
}

function NoResults() {
  const setQuery = useStore((s) => s.setQuery);
  const query = useStore((s) => s.query);
  return (
    <div className="flex h-full flex-col items-center justify-center gap-2 text-center">
      <SearchX className="mb-1 h-10 w-10 text-label-3" strokeWidth={1.25} />
      <h2 className="text-[15px] font-semibold">No Results</h2>
      {query && <button className="text-[13px] text-accent" onClick={() => setQuery("")}>Clear Search</button>}
    </div>
  );
}

function useKeyboard(win: FileWindow, searchRef: React.RefObject<HTMLInputElement | null>) {
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const s = useStore.getState();
      if (!s.library) return;
      const typing = e.target instanceof HTMLInputElement || e.target instanceof HTMLTextAreaElement;
      if (e.metaKey && e.key === "f") { e.preventDefault(); searchRef.current?.focus(); searchRef.current?.select(); return; }
      if (e.metaKey && e.altKey && e.code === "KeyI") { e.preventDefault(); s.toggleInspector(); return; }
      if (typing) return;
      if (e.metaKey && e.key === "1") { e.preventDefault(); s.setView("grid"); }
      else if (e.metaKey && e.key === "2") { e.preventDefault(); s.setView("list"); }
      else if (e.metaKey && (e.key === "=" || e.key === "+")) { e.preventDefault(); s.setZoom(s.zoom + 30); }
      else if (e.metaKey && e.key === "-") { e.preventDefault(); s.setZoom(s.zoom - 30); }
      else if (e.metaKey && e.key === "a") {
        // Selects every loaded item; a full-library id query comes with the M4 query engine.
        e.preventDefault();
        const items: FileItem[] = [];
        for (let i = 0; i < win.total; i++) {
          const f = win.get(i);
          if (f) items.push(f);
        }
        s.selectItems(items);
      } else if (e.key === "Escape") s.clearSelection();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [win, searchRef]);
}
