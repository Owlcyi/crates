// Mirrors flib-core's serde models (camelCase). Keep in sync with crates/core/src/model.rs.

export interface LibrarySummary {
  id: string;
  name: string;
  createdAt: number;
  lastOpenedAt: number | null;
  fileCount: number;
  tagCount: number;
}

export type FileKind =
  | "image" | "video" | "audio" | "pdf" | "document"
  | "spreadsheet" | "presentation" | "code" | "font" | "archive" | "model" | "package" | "other";

export type FileStatus = "ok" | "missing" | "offline";

export interface FileItem {
  id: number;
  name: string;
  ext: string;
  kind: FileKind;
  path: string;
  size: number;
  mtime: number;
  addedAt: number;
  width?: number;
  height?: number;
  durationMs?: number;
  rating: number;
  tagIds: number[];
  status: FileStatus;
  /** Demo-only: seed for the generated placeholder artwork. */
  seed?: number;
}

/** Apple system palette names; rendered with the matching system colour. */
export type TagColor =
  | "red" | "orange" | "yellow" | "green" | "mint" | "teal" | "cyan"
  | "blue" | "indigo" | "purple" | "pink" | "brown" | "gray";

export interface Tag {
  id: number;
  name: string;
  color: TagColor | null;
  parentIds: number[];
  isCategory: boolean;
}

export interface Collection {
  id: number;
  name: string;
  kind: "manual" | "smart";
  icon?: string;
}

export type Source =
  | { type: "all" }
  | { type: "recent" }
  | { type: "untagged" }
  | { type: "missing" }
  | { type: "kind"; kind: FileKind }
  | { type: "root"; id: number }
  | { type: "tag"; id: number }
  | { type: "collection"; id: number };

export type SortKey = "name" | "mtime" | "addedAt" | "size" | "kind";

// ---- M1: folders, scanning, paged queries (mirror crates/core/src/model.rs) ----

export interface RootInfo {
  id: number;
  name: string;
  path: string;
  status: "online" | "offline" | "missing";
  fileCount: number;
  volumeLabel: string | null;
  isRemovable: boolean;
  lastScannedAt: number | null;
}

export interface LibraryStats {
  total: number;
  untagged: number;
  missing: number;
  byKind: Record<string, number>;
  roots: RootInfo[];
}

export type ScanPhase = "walking" | "saving" | "done" | "offline" | "cancelled";

export interface ScanProgress {
  rootId: number;
  phase: ScanPhase;
  scanned: number;
  added: number;
  updated: number;
  relinked: number;
  missing: number;
  errors: number;
  elapsedMs: number;
}

export interface FileQuery {
  source: Source;
  text: string;
  sort: SortKey;
  ascending: boolean;
  offset: number;
  limit: number;
}

export interface FileRow {
  id: number;
  rootId: number;
  name: string;
  ext: string;
  kind: string;
  path: string;
  size: number;
  mtime: number;
  addedAt: number;
  width: number | null;
  height: number | null;
  durationMs: number | null;
  rating: number;
  status: string;
  tagIds: number[];
}

export interface FilePage {
  total: number;
  offset: number;
  items: FileRow[];
}
