// Deterministic demo content for designing the interface before indexing (M1) exists.
// Only used for the "demo" library in browser preview.

import type { Collection, FileItem, FileKind, Tag } from "./types";

function mulberry32(seed: number) {
  return () => {
    seed |= 0;
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export const demoTags: Tag[] = [
  { id: 1, name: "Design", color: "purple", parentIds: [], isCategory: true },
  { id: 2, name: "Logos", color: "purple", parentIds: [1], isCategory: false },
  { id: 3, name: "UI Inspiration", color: "indigo", parentIds: [1], isCategory: false },
  { id: 4, name: "Typography", color: "pink", parentIds: [1], isCategory: false },
  { id: 5, name: "Photos", color: "blue", parentIds: [], isCategory: true },
  { id: 6, name: "Travel", color: "teal", parentIds: [5], isCategory: false },
  { id: 7, name: "Japan", color: "red", parentIds: [6], isCategory: false },
  { id: 8, name: "Iceland", color: "cyan", parentIds: [6], isCategory: false },
  { id: 9, name: "Family", color: "orange", parentIds: [5], isCategory: false },
  { id: 10, name: "Work", color: "gray", parentIds: [], isCategory: true },
  { id: 11, name: "Clients", color: "gray", parentIds: [10], isCategory: false },
  { id: 12, name: "Acme Corp", color: "green", parentIds: [11], isCategory: false },
  { id: 13, name: "Northwind", color: "mint", parentIds: [11], isCategory: false },
  { id: 14, name: "Invoices", color: "yellow", parentIds: [10], isCategory: false },
  { id: 15, name: "University", color: "blue", parentIds: [], isCategory: false },
  { id: 16, name: "Lecture Notes", color: "brown", parentIds: [15], isCategory: false },
  { id: 17, name: "Reference", color: null, parentIds: [], isCategory: false },
  { id: 18, name: "Favourite", color: "yellow", parentIds: [], isCategory: false },
];

export const demoCollections: Collection[] = [
  { id: 1, name: "Portfolio 2026", kind: "manual" },
  { id: 2, name: "Moodboard", kind: "manual" },
  { id: 3, name: "Large Videos", kind: "smart" },
  { id: 4, name: "Unrated Photos", kind: "smart" },
  { id: 5, name: "This Week", kind: "smart" },
];

const KINDS: { kind: FileKind; exts: string[]; weight: number; words: string[] }[] = [
  { kind: "image", exts: ["jpg", "png", "heic", "webp", "raw"], weight: 46, words: ["IMG", "Shot", "Sunset", "Studio", "Portrait", "Street", "Mountain", "Harbor"] },
  { kind: "video", exts: ["mov", "mp4"], weight: 9, words: ["Clip", "Timelapse", "Interview", "Drone"] },
  { kind: "pdf", exts: ["pdf"], weight: 11, words: ["Brief", "Report", "Invoice", "Paper", "Slides"] },
  { kind: "document", exts: ["docx", "pages", "md"], weight: 8, words: ["Notes", "Draft", "Proposal", "Essay"] },
  { kind: "spreadsheet", exts: ["xlsx", "numbers", "csv"], weight: 5, words: ["Budget", "Grades", "Inventory"] },
  { kind: "presentation", exts: ["key", "pptx"], weight: 4, words: ["Pitch", "Lecture", "Review"] },
  { kind: "audio", exts: ["mp3", "wav", "m4a"], weight: 5, words: ["Voice Memo", "Track", "Podcast"] },
  { kind: "code", exts: ["c", "ts", "rs", "py"], weight: 6, words: ["main", "parser", "utils", "server"] },
  { kind: "font", exts: ["otf", "ttf"], weight: 3, words: ["Grotesk", "Serif Display", "Mono"] },
  { kind: "archive", exts: ["zip", "dmg"], weight: 3, words: ["Assets", "Backup", "Export"] },
];

export function generateDemoFiles(count = 640): FileItem[] {
  const rand = mulberry32(42);
  const pick = <T,>(a: readonly T[]): T => a[Math.floor(rand() * a.length)] as T;
  const total = KINDS.reduce((s, k) => s + k.weight, 0);
  const now = Date.UTC(2026, 11, 13);
  const files: FileItem[] = [];

  for (let i = 0; i < count; i++) {
    let r = rand() * total;
    const k = KINDS.find((x) => (r -= x.weight) < 0) ?? KINDS[0]!;
    const ext = pick(k.exts);
    const word = pick(k.words);
    const name = k.kind === "code" ? `${word}_${i}.${ext}` : `${word} ${String(1000 + i).slice(1)}.${ext}`;
    const portrait = rand() < 0.3;
    const visual = k.kind === "image" || k.kind === "video";
    const w = visual ? (portrait ? 3024 : 4032) : undefined;
    const h = visual ? (portrait ? 4032 : rand() < 0.5 ? 2268 : 3024) : undefined;
    const tagCount = rand() < 0.15 ? 0 : 1 + Math.floor(rand() * 3);
    const tagIds = Array.from(new Set(Array.from({ length: tagCount }, () => pick(demoTags).id)));
    const ageDays = Math.floor(rand() ** 2 * 900);
    files.push({
      id: i + 1,
      name,
      ext,
      kind: k.kind,
      path: `${pick(["~/Pictures", "~/Documents", "/Volumes/Archive", "~/Desktop"])}/${pick(["2024", "2025", "2026", "Projects", "Inbox"])}/${name}`,
      size: Math.floor((visual ? 2e6 : 4e4) + rand() * (k.kind === "video" ? 9e8 : visual ? 2.4e7 : 6e6)),
      mtime: now - ageDays * 864e5 - Math.floor(rand() * 864e5),
      addedAt: now - Math.floor(ageDays * 0.6) * 864e5,
      width: w,
      height: h,
      durationMs: k.kind === "video" || k.kind === "audio" ? Math.floor(5e3 + rand() * 6e5) : undefined,
      rating: rand() < 0.5 ? 0 : 1 + Math.floor(rand() * 5),
      tagIds,
      status: rand() < 0.015 ? "missing" : rand() < 0.02 ? "offline" : "ok",
      seed: Math.floor(rand() * 1e9),
    });
  }
  return files;
}
