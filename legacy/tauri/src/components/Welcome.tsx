import { useEffect, useState } from "react";
import { ChevronRight, Plus } from "lucide-react";
import { api, errorMessage, isTauri } from "../lib/api";
import type { LibrarySummary } from "../lib/types";
import { formatShortDate } from "../lib/format";

export function Welcome({ onOpen }: { onOpen: (lib: LibrarySummary) => void }) {
  const [libs, setLibs] = useState<LibrarySummary[] | null>(null);
  const [creating, setCreating] = useState(false);
  const [name, setName] = useState("");
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    api.listLibraries().then(setLibs, (e) => setError(errorMessage(e)));
  }, []);

  async function open(id: string) {
    try {
      onOpen(await api.openLibrary(id));
    } catch (e) {
      setError(errorMessage(e));
    }
  }

  async function create(e: React.FormEvent) {
    e.preventDefault();
    try {
      const lib = await api.createLibrary(name);
      await open(lib.id);
    } catch (err) {
      setError(errorMessage(err));
    }
  }

  return (
    <div data-tauri-drag-region className="flex h-full items-center justify-center p-8">
      <div className="glass animate-pop-in w-[440px] rounded-[22px] p-7">
        <div className="mb-5 flex flex-col items-center text-center">
          <img src="/app-icon.svg" alt="" className="mb-3 h-20 w-20 drop-shadow-md" draggable={false} />
          <h1 className="text-[22px] font-semibold tracking-tight">Welcome to Library</h1>
          <p className="mt-1 text-[13px] text-label-2">
            Organise every file with tags, collections and search. Your originals never move.
          </p>
        </div>

        {libs && libs.length > 0 && (
          <ul className="mb-3 overflow-hidden rounded-xl bg-fill">
            {libs.map((l) => (
              <li key={l.id} className="border-b border-separator last:border-b-0">
                <button onClick={() => open(l.id)} className="flex w-full items-center gap-3 px-3 py-2.5 text-left hover:bg-fill-2">
                  <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-accent text-[13px] font-semibold text-white">
                    {l.name.slice(0, 1).toUpperCase()}
                  </div>
                  <div className="min-w-0 flex-1">
                    <div className="truncate font-medium">{l.name}</div>
                    <div className="text-[11px] text-label-2">
                      {l.fileCount.toLocaleString()} items · {l.lastOpenedAt ? `Opened ${formatShortDate(l.lastOpenedAt)}` : `Created ${formatShortDate(l.createdAt)}`}
                    </div>
                  </div>
                  <ChevronRight className="h-4 w-4 text-label-3" />
                </button>
              </li>
            ))}
          </ul>
        )}

        {creating ? (
          <form onSubmit={create} className="flex gap-2">
            <input
              autoFocus value={name} onChange={(e) => setName(e.target.value)} maxLength={120}
              placeholder="Library name"
              className="h-8 flex-1 rounded-lg bg-content px-3 text-[13px] outline-none ring-1 ring-separator focus:ring-2 focus:ring-accent"
              onKeyDown={(e) => e.key === "Escape" && setCreating(false)}
            />
            <button type="submit" disabled={!name.trim()}
                    className="h-8 rounded-lg bg-accent px-4 text-[13px] font-medium text-white disabled:opacity-40">
              Create
            </button>
          </form>
        ) : (
          <button onClick={() => setCreating(true)}
                  className="flex h-8 w-full items-center justify-center gap-1.5 rounded-lg bg-accent text-[13px] font-medium text-white hover:brightness-110 active:brightness-95">
            <Plus className="h-4 w-4" /> New Library…
          </button>
        )}

        {error && <p role="alert" className="mt-3 text-center text-[12px]" style={{ color: "var(--sys-red)" }}>{error}</p>}
        {!isTauri && (
          <p className="mt-4 text-center text-[11px] text-label-3">Browser preview: data is a local demo.</p>
        )}
      </div>
    </div>
  );
}
