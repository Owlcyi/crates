import { memo, useState } from "react";
import { isTauri } from "../lib/api";
import { useStore } from "../store";
import { CloudOff, Film, Image as ImageIcon, Link2Off, Play } from "lucide-react";
import type { FileItem, FileKind, TagColor } from "../lib/types";
import { formatDuration } from "../lib/format";

export const tagColorVar = (c: TagColor | null) => (c ? `var(--sys-${c})` : "var(--sys-gray)");

const DOC_TINT: Partial<Record<FileKind, TagColor>> = {
  pdf: "red", document: "blue", spreadsheet: "green", presentation: "orange",
  code: "indigo", font: "gray", archive: "brown", audio: "pink", model: "teal", package: "gray", other: "gray",
};

/** Deterministic "photo" made of gradients: a stand-in until QuickLook thumbnails (M2). */
function photoStyle(seed: number): React.CSSProperties {
  const h = seed % 360;
  const h2 = (h + 40 + (seed % 80)) % 360;
  const sun = 20 + (seed % 60);
  return {
    background: `
      radial-gradient(circle at ${sun}% ${25 + (seed % 20)}%, hsl(${(h + 30) % 360} 100% 85% / 0.9) 0 6%, transparent 18%),
      linear-gradient(170deg, transparent 55%, hsl(${h2} 35% 28%) 56% 70%, hsl(${h2} 30% 18%) 100%),
      linear-gradient(180deg, hsl(${h} 70% 72%), hsl(${(h + 20) % 360} 60% 55%))`,
  };
}

interface Props {
  file: FileItem;
  /** Fit inside a square box of this size, preserving aspect ratio. */
  box: number;
  rounded?: number;
}

/** URL of a cached QuickLook thumbnail. Size class 1 is used when the box needs more than 512 px. */
export function thumbUrl(libraryId: string, file: FileItem, box: number): string {
  const cls = box * (window.devicePixelRatio || 1) > 512 ? 1 : 0;
  return `thumb://localhost/${libraryId}/${file.id}/${cls}?v=${file.mtime}-${file.size}`;
}

export const Thumb = memo(function Thumb(props: Props) {
  const libraryId = useStore((s) => s.library?.id);
  const real = isTauri && props.file.seed === undefined && libraryId && props.box >= 24;
  if (!real) return <Placeholder {...props} />;
  const src = thumbUrl(libraryId, props.file, props.box);
  return <RealThumb key={src} src={src} {...props} />;
});

/** Shows the placeholder until the QuickLook image arrives, then fades it in. */
function RealThumb({ src, ...props }: Props & { src: string }) {
  const [state, setState] = useState<"loading" | "ok" | "error">("loading");
  const { file, box } = props;
  const dim = file.status !== "ok";
  return (
    <div className="relative flex items-center justify-center" style={{ width: box, height: box }}>
      {state !== "ok" && (
        <div className={`absolute inset-0 ${state === "loading" ? "opacity-60" : ""}`}>
          <Placeholder {...props} />
        </div>
      )}
      <img
        src={src}
        alt=""
        draggable={false}
        decoding="async"
        onLoad={() => setState("ok")}
        onError={() => setState("error")}
        className="relative transition-opacity duration-200"
        style={{
          maxWidth: box,
          maxHeight: box,
          opacity: state === "ok" ? (dim ? 0.45 : 1) : 0,
          // drop-shadow follows transparency, so it suits photos and icons alike
          filter: `drop-shadow(0 0.5px 0.5px rgb(0 0 0 / 0.2)) drop-shadow(0 1px 3px rgb(0 0 0 / 0.12))${dim ? " grayscale(1)" : ""}`,
        }}
      />
      {state === "ok" && file.kind === "video" && box >= 64 && (
        <div className="absolute flex items-center justify-center rounded-full bg-black/35 backdrop-blur-sm"
             style={{ width: box * 0.18, height: box * 0.18 }}>
          <Play className="text-white" fill="white" style={{ width: box * 0.07, height: box * 0.07 }} />
        </div>
      )}
      {state === "ok" && dim && box >= 48 && <StatusBadge file={file} />}
    </div>
  );
}

function StatusBadge({ file }: { file: FileItem }) {
  return (
    <div className="absolute flex h-7 w-7 items-center justify-center rounded-full glass"
         title={file.status === "offline" ? "On a disconnected drive" : "File can't be found"}>
      {file.status === "offline"
        ? <CloudOff className="h-3.5 w-3.5 text-label-2" />
        : <Link2Off className="h-3.5 w-3.5" style={{ color: "var(--sys-red)" }} />}
    </div>
  );
}

function Placeholder({ file, box, rounded = 6 }: Props) {
  const visual = file.kind === "image" || file.kind === "video";
  // Demo files carry a seed for generated artwork; real files show a type tile until QuickLook answers.
  const art = visual && file.seed !== undefined;
  const aspect = visual && file.width && file.height ? file.width / file.height : visual ? 4 / 3 : 0.77;
  const w = aspect >= 1 ? box : Math.round(box * aspect);
  const h = aspect >= 1 ? Math.round(box / aspect) : box;
  const dim = file.status !== "ok";
  const compact = box < 48; // list-row icons: no badges or labels

  return (
    <div className="relative flex items-center justify-center" style={{ width: box, height: box }}>
      <div
        className="relative overflow-hidden"
        style={{
          width: w,
          height: h,
          borderRadius: rounded,
          boxShadow: "0 0 0 0.5px rgb(0 0 0 / 0.14), 0 1px 3px rgb(0 0 0 / 0.12)",
          opacity: dim ? 0.45 : 1,
          filter: dim ? "grayscale(1)" : undefined,
          ...(art ? photoStyle(file.seed!) : visual ? { background: "var(--fill-2)" } : { background: "white" }),
        }}
      >
        {!visual && (compact ? <MiniDoc file={file} /> : <DocFace file={file} height={h} />)}
        {visual && !art && !compact && <MediaTile file={file} box={box} />}
        {file.kind === "video" && art && !dim && !compact && (
          <>
            <div className="absolute inset-0 flex items-center justify-center">
              <div className="flex items-center justify-center rounded-full bg-black/35 backdrop-blur-sm"
                   style={{ width: box * 0.2, height: box * 0.2 }}>
                <Play className="text-white" fill="white" style={{ width: box * 0.08, height: box * 0.08 }} />
              </div>
            </div>
            {file.durationMs && box > 90 && (
              <span className="absolute right-1 bottom-1 rounded bg-black/55 px-1 text-[10px] font-medium text-white tabular-nums">
                {formatDuration(file.durationMs)}
              </span>
            )}
          </>
        )}
      </div>
      {dim && !compact && <StatusBadge file={file} />}
    </div>
  );
}

function DocFace({ file, height }: { file: FileItem; height: number }) {
  const tint = tagColorVar(DOC_TINT[file.kind] ?? "gray");
  const lines = Math.max(3, Math.floor(height / 16));
  return (
    <div className="absolute inset-0 flex flex-col" style={{ padding: "12% 12% 32%" }}>
      <div className="flex flex-1 flex-col gap-[6%] overflow-hidden">
        {Array.from({ length: lines }, (_, i) => (
          <div key={i} className="h-[3px] shrink-0 rounded-full bg-black/10"
               style={{ width: `${55 + (((file.seed ?? file.id * 2654435761) >>> i) % 40)}%` }} />
        ))}
      </div>
      <div className="absolute inset-x-0 bottom-[12%] flex justify-center">
        <span className="rounded px-1.5 py-px text-[10px] font-bold tracking-wide text-white uppercase"
              style={{ background: tint, fontSize: Math.max(8, Math.min(13, height / 11)) }}>
          {file.ext}
        </span>
      </div>
    </div>
  );
}

function MiniDoc({ file }: { file: FileItem }) {
  const tint = tagColorVar(DOC_TINT[file.kind] ?? "gray");
  return (
    <div className="absolute inset-0 flex flex-col justify-end">
      <div className="h-[38%]" style={{ background: tint }} />
    </div>
  );
}

function MediaTile({ file, box }: { file: FileItem; box: number }) {
  const Icon = file.kind === "video" ? Film : ImageIcon;
  return (
    <div className="absolute inset-0 flex flex-col items-center justify-center gap-1 text-label-3">
      <Icon style={{ width: box * 0.22, height: box * 0.22 }} strokeWidth={1.25} />
      {box > 90 && <span className="text-[10px] font-semibold tracking-wide uppercase">{file.ext}</span>}
    </div>
  );
}
