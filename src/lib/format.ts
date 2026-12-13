const sizeFmt = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });

export function formatBytes(bytes: number): string {
  if (bytes < 1000) return `${bytes} bytes`;
  const units = ["KB", "MB", "GB", "TB"];
  let v = bytes / 1000;
  let i = 0;
  while (v >= 1000 && i < units.length - 1) {
    v /= 1000;
    i++;
  }
  return `${sizeFmt.format(v)} ${units[i]}`; // macOS uses decimal units, like Finder
}

const dateFmt = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });
const shortDate = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short", year: "numeric" });

export const formatDate = (ms: number) => dateFmt.format(ms);
export const formatShortDate = (ms: number) => shortDate.format(ms);

export function formatDuration(ms: number): string {
  const s = Math.round(ms / 1000);
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = String(s % 60).padStart(2, "0");
  return h ? `${h}:${String(m).padStart(2, "0")}:${sec}` : `${m}:${sec}`;
}

export const KIND_LABEL: Record<string, string> = {
  image: "Image", video: "Movie", audio: "Audio", pdf: "PDF Document", document: "Document",
  spreadsheet: "Spreadsheet", presentation: "Presentation", code: "Source Code",
  font: "Font", archive: "Archive", other: "Document",
};
