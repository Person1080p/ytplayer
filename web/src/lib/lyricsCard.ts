export type LyricLine = {
  /** Timestamp in seconds from start of track (with LRC `[offset:]` applied). */
  time: number;
  text: string;
};

export type LyricsCardThemeId =
  | "midnightCrimson"
  | "albumGlow"
  | "obsidianGlass"
  | "vinylCream"
  | "neonDusk";

export type LyricsCardTheme = {
  id: LyricsCardThemeId;
  title: string;
  primaryText: string;
  secondaryText: string;
  accentColor: string;
  swatchColors: readonly [string, string];
};

export type LyricsCardOptions = {
  lines: string[];
  title: string;
  artist: string;
  album?: string;
  coverUrl?: string;
  theme: LyricsCardThemeId;
};

/** 5 styled Lyrics Card themes matching iOS `LyricsShareSheet.swift`. */
export const LYRICS_CARD_THEMES: readonly LyricsCardTheme[] = [
  {
    id: "midnightCrimson",
    title: "Midnight Crimson",
    primaryText: "#ffffff",
    secondaryText: "rgba(255, 255, 255, 0.72)",
    accentColor: "#ff4d6d",
    swatchColors: ["#1c0810", "#701532"],
  },
  {
    id: "albumGlow",
    title: "Album Glow",
    primaryText: "#ffffff",
    secondaryText: "rgba(255, 255, 255, 0.72)",
    accentColor: "#ffffff",
    swatchColors: ["#262630", "#59425a"],
  },
  {
    id: "obsidianGlass",
    title: "Obsidian Glass",
    primaryText: "#ffffff",
    secondaryText: "rgba(255, 255, 255, 0.72)",
    accentColor: "#94a3ff",
    swatchColors: ["#0b0d14", "#242a42"],
  },
  {
    id: "vinylCream",
    title: "Vinyl Cream",
    primaryText: "#1a1714",
    secondaryText: "#5c5347",
    accentColor: "#c22949",
    swatchColors: ["#f5efe3", "#e3d5bc"],
  },
  {
    id: "neonDusk",
    title: "Neon Dusk",
    primaryText: "#ffffff",
    secondaryText: "rgba(255, 255, 255, 0.72)",
    accentColor: "#ff6ec7",
    swatchColors: ["#180e3b", "#a62666"],
  },
] as const;

export const LYRICS_CARD_THEME_MAP: Record<LyricsCardThemeId, LyricsCardTheme> = Object.fromEntries(
  LYRICS_CARD_THEMES.map((t) => [t.id, t]),
) as Record<LyricsCardThemeId, LyricsCardTheme>;

// ---- LRC Parsing --------------------------------------------------------------------------

/** Parses `"mm:ss"`, `"mm:ss.xx"`, or `"h:mm:ss.xx"` into seconds, or `null` if not a timestamp. */
function parseTimestamp(tag: string): number | null {
  const parts = tag.split(":");
  if (parts.length < 2 || parts.length > 3) return null;
  const last = parts[parts.length - 1];
  const secParts = last.split(".");
  if (secParts.length < 1 || secParts.length > 2) return null;
  if (!/^\d+$/.test(secParts[0])) return null;
  const seconds = Number(secParts[0]);
  let fraction = 0;
  if (secParts.length === 2) {
    if (!/^\d+$/.test(secParts[1])) return null;
    fraction = Number(`0.${secParts[1]}`);
  }
  let total = 0;
  for (let i = 0; i < parts.length - 1; i++) {
    if (!/^\d+$/.test(parts[i])) return null;
    total = total * 60 + Number(parts[i]);
  }
  return total * 60 + seconds + fraction;
}

function stripWordTags(s: string): string {
  if (!s.includes("<")) return s;
  return s.replace(/<\d{1,2}:\d{2}(?:[.:]\d+)?>/g, "").replace(/  +/g, " ");
}

/**
 * Parses synced LRC text (`[mm:ss.xx]lyric`) with support for multiple timestamps per line,
 * `[offset:±ms]`, metadata tags, enhanced word timestamps (`<mm:ss.xx>`), and instrumental gaps.
 */
export function parseLRC(raw: string): LyricLine[] {
  const entries: { time: number; text: string; order: number }[] = [];
  let offsetSec = 0;
  let order = 0;

  const lines = raw.replace(/\r\n/g, "\n").split(/[\n\r]/);
  for (const rawLine of lines) {
    let rest = rawLine.replace(/^[ \t\uFEFF]+/, "");
    const times: number[] = [];
    let isMeta = false;

    while (rest.startsWith("[")) {
      const close = rest.indexOf("]");
      if (close === -1) break;
      const tag = rest.slice(1, close);
      const ts = parseTimestamp(tag);
      if (ts !== null) {
        times.push(ts);
      } else {
        const colon = tag.indexOf(":");
        if (colon !== -1 && times.length === 0) {
          const key = tag.slice(0, colon).trim().toLowerCase();
          const value = tag.slice(colon + 1).trim();
          if (key === "offset") {
            const ms = Number(value);
            if (Number.isFinite(ms)) offsetSec = ms / 1000;
          }
          isMeta = true;
          break;
        }
        break;
      }
      rest = rest.slice(close + 1);
    }

    if (isMeta || times.length === 0) continue;
    const text = stripWordTags(rest).trim();
    for (const time of times) {
      entries.push({ time, text, order: order++ });
    }
  }

  // Positive LRC offset shifts lyrics earlier.
  const shifted = entries
    .map((e) => ({ time: Math.max(0, e.time - offsetSec), text: e.text, order: e.order }))
    .sort((a, b) => (a.time !== b.time ? a.time - b.time : a.order - b.order))
    .map(({ time, text }) => ({ time, text }));

  // Drop leading blank instrumental markers before the first lyric line.
  while (shifted.length > 1 && shifted[0].text === "") {
    shifted.shift();
  }
  return shifted;
}

/**
 * Returns the index of the active lyric line at `currentTime` (with optional `lookAhead` seconds),
 * or `-1` before the first line or when `lines` is empty. Uses binary search; expects sorted `lines`.
 */
export function activeLyricIndex(
  lines: readonly LyricLine[],
  currentTime: number,
  lookAhead = 0.2,
): number {
  if (lines.length === 0 || !Number.isFinite(currentTime)) return -1;
  const target = currentTime + lookAhead;
  let lo = 0;
  let hi = lines.length - 1;
  let found = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >>> 1;
    if (lines[mid].time <= target) {
      found = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return found;
}

// ---- Canvas Card Rendering (1080 × 1350 PNG) ----------------------------------------------

const CARD_W = 1080;
const CARD_H = 1350;
const PAD = 84;
const CONTENT_W = CARD_W - PAD * 2;
const SANS_FONT = '-apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", Roboto, sans-serif';
const SERIF_FONT = 'Georgia, "New York", "Times New Roman", serif';

function loadCoverImage(url?: string): Promise<HTMLImageElement | null> {
  if (!url || typeof Image === "undefined") return Promise.resolve(null);
  return new Promise((resolve) => {
    const img = new Image();
    img.crossOrigin = "anonymous";
    img.decoding = "async";
    img.onload = () => resolve(img);
    img.onerror = () => resolve(null);
    img.src = url;
  });
}

function roundedRectPath(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  w: number,
  h: number,
  r: number,
) {
  const radius = Math.min(r, w / 2, h / 2);
  ctx.beginPath();
  ctx.moveTo(x + radius, y);
  ctx.arcTo(x + w, y, x + w, y + h, radius);
  ctx.arcTo(x + w, y + h, x, y + h, radius);
  ctx.arcTo(x, y + h, x, y, radius);
  ctx.arcTo(x, y, x + w, y, radius);
  ctx.closePath();
}

function drawCoverFit(
  ctx: CanvasRenderingContext2D,
  img: HTMLImageElement,
  x: number,
  y: number,
  w: number,
  h: number,
) {
  const iw = img.naturalWidth || img.width;
  const ih = img.naturalHeight || img.height;
  if (!iw || !ih) return;
  const scale = Math.max(w / iw, h / ih);
  const sw = w / scale;
  const sh = h / scale;
  const sx = (iw - sw) / 2;
  const sy = (ih - sh) / 2;
  ctx.drawImage(img, sx, sy, sw, sh, x, y, w, h);
}

function wrapText(
  ctx: CanvasRenderingContext2D,
  text: string,
  maxWidth: number,
  maxLines?: number,
): string[] {
  const words = text.trim().split(/\s+/).filter(Boolean);
  if (words.length === 0) return [];
  const out: string[] = [];
  let line = "";

  const pushLine = (l: string) => {
    out.push(l);
  };

  for (const word of words) {
    const candidate = line ? `${line} ${word}` : word;
    if (ctx.measureText(candidate).width <= maxWidth) {
      line = candidate;
      continue;
    }
    if (line) {
      pushLine(line);
      line = "";
    }
    if (ctx.measureText(word).width <= maxWidth) {
      line = word;
    } else {
      // Break an overly long token cleanly by characters.
      let chunk = "";
      for (const ch of word) {
        if (ctx.measureText(chunk + ch).width > maxWidth && chunk) {
          pushLine(chunk);
          chunk = ch;
        } else {
          chunk += ch;
        }
      }
      line = chunk;
    }
  }
  if (line) pushLine(line);

  if (maxLines && out.length > maxLines) {
    const trimmed = out.slice(0, maxLines);
    let last = trimmed[maxLines - 1];
    while (last.length > 1 && ctx.measureText(`${last}…`).width > maxWidth) {
      last = last.slice(0, -1).trimEnd();
    }
    trimmed[maxLines - 1] = `${last}…`;
    return trimmed;
  }
  return out;
}

function drawBackground(
  ctx: CanvasRenderingContext2D,
  themeId: LyricsCardThemeId,
  cover: HTMLImageElement | null,
) {
  switch (themeId) {
    case "midnightCrimson": {
      const grad = ctx.createLinearGradient(0, 0, CARD_W, CARD_H);
      grad.addColorStop(0, "#16070d");
      grad.addColorStop(0.5, "#4f1026");
      grad.addColorStop(1, "#0d0b10");
      ctx.fillStyle = grad;
      ctx.fillRect(0, 0, CARD_W, CARD_H);

      const glow = ctx.createRadialGradient(CARD_W, 0, 20, CARD_W, 0, 720);
      glow.addColorStop(0, "rgba(255, 77, 109, 0.35)");
      glow.addColorStop(1, "rgba(255, 77, 109, 0)");
      ctx.fillStyle = glow;
      ctx.fillRect(0, 0, CARD_W, CARD_H);
      break;
    }

    case "albumGlow": {
      ctx.fillStyle = "#121218";
      ctx.fillRect(0, 0, CARD_W, CARD_H);
      if (cover) {
        ctx.save();
        try {
          ctx.filter = "blur(64px) saturate(1.35)";
        } catch {
          // Safari older versions may ignore ctx.filter; scrim still keeps contrast high.
        }
        const pad = 160;
        drawCoverFit(ctx, cover, -pad, -pad, CARD_W + pad * 2, CARD_H + pad * 2);
        ctx.restore();
      } else {
        const grad = ctx.createLinearGradient(0, 0, CARD_W, CARD_H);
        grad.addColorStop(0, "#261d36");
        grad.addColorStop(0.5, "#5c2142");
        grad.addColorStop(1, "#111118");
        ctx.fillStyle = grad;
        ctx.fillRect(0, 0, CARD_W, CARD_H);
      }
      const scrim = ctx.createLinearGradient(0, 0, 0, CARD_H);
      scrim.addColorStop(0, "rgba(0, 0, 0, 0.35)");
      scrim.addColorStop(1, "rgba(0, 0, 0, 0.68)");
      ctx.fillStyle = scrim;
      ctx.fillRect(0, 0, CARD_W, CARD_H);
      break;
    }

    case "obsidianGlass": {
      const grad = ctx.createLinearGradient(0, 0, CARD_W, CARD_H);
      grad.addColorStop(0, "#080a10");
      grad.addColorStop(0.5, "#15192b");
      grad.addColorStop(1, "#0b0c12");
      ctx.fillStyle = grad;
      ctx.fillRect(0, 0, CARD_W, CARD_H);

      const glow = ctx.createRadialGradient(0, CARD_H, 30, 0, CARD_H, 780);
      glow.addColorStop(0, "rgba(124, 58, 237, 0.28)");
      glow.addColorStop(1, "rgba(124, 58, 237, 0)");
      ctx.fillStyle = glow;
      ctx.fillRect(0, 0, CARD_W, CARD_H);

      ctx.save();
      roundedRectPath(ctx, 44, 44, CARD_W - 88, CARD_H - 88, 48);
      ctx.fillStyle = "rgba(255, 255, 255, 0.06)";
      ctx.fill();
      ctx.strokeStyle = "rgba(255, 255, 255, 0.16)";
      ctx.lineWidth = 2;
      ctx.stroke();
      ctx.restore();
      break;
    }

    case "vinylCream": {
      const grad = ctx.createLinearGradient(0, 0, CARD_W, CARD_H);
      grad.addColorStop(0, "#f7f2e7");
      grad.addColorStop(1, "#e9dec8");
      ctx.fillStyle = grad;
      ctx.fillRect(0, 0, CARD_W, CARD_H);

      ctx.save();
      ctx.beginPath();
      ctx.arc(CARD_W / 2 + 420, CARD_H / 2 + 420, 460, 0, Math.PI * 2);
      ctx.strokeStyle = "rgba(26, 23, 20, 0.06)";
      ctx.lineWidth = 28;
      ctx.stroke();
      ctx.restore();
      break;
    }

    case "neonDusk": {
      const grad = ctx.createLinearGradient(0, 0, CARD_W, CARD_H);
      grad.addColorStop(0, "#120b2e");
      grad.addColorStop(0.38, "#451661");
      grad.addColorStop(0.72, "#a12559");
      grad.addColorStop(1, "#1a0e29");
      ctx.fillStyle = grad;
      ctx.fillRect(0, 0, CARD_W, CARD_H);

      const glow = ctx.createRadialGradient(0, 0, 20, 0, 0, 680);
      glow.addColorStop(0, "rgba(255, 110, 199, 0.34)");
      glow.addColorStop(1, "rgba(255, 110, 199, 0)");
      ctx.fillStyle = glow;
      ctx.fillRect(0, 0, CARD_W, CARD_H);
      break;
    }
  }
}

function drawArtworkThumb(
  ctx: CanvasRenderingContext2D,
  cover: HTMLImageElement | null,
  theme: LyricsCardTheme,
) {
  const size = 156;
  const radius = 28;
  const x = PAD;
  const y = PAD;

  ctx.save();
  ctx.shadowColor = "rgba(0, 0, 0, 0.32)";
  ctx.shadowBlur = 24;
  ctx.shadowOffsetY = 10;
  roundedRectPath(ctx, x, y, size, size, radius);
  ctx.fillStyle = "rgba(0, 0, 0, 0.25)";
  ctx.fill();
  ctx.restore();

  ctx.save();
  roundedRectPath(ctx, x, y, size, size, radius);
  ctx.clip();
  if (cover) {
    drawCoverFit(ctx, cover, x, y, size, size);
  } else {
    ctx.fillStyle = "rgba(0, 0, 0, 0.25)";
    ctx.fillRect(x, y, size, size);
    ctx.fillStyle = theme.secondaryText;
    ctx.font = `700 64px ${SANS_FONT}`;
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillText("♪", x + size / 2, y + size / 2 + 4);
  }
  ctx.restore();
}

function drawWaveformBadge(ctx: CanvasRenderingContext2D, cx: number, cy: number, accent: string) {
  ctx.save();
  ctx.beginPath();
  ctx.arc(cx, cy, 28, 0, Math.PI * 2);
  ctx.globalAlpha = 0.22;
  ctx.fillStyle = accent;
  ctx.fill();
  ctx.globalAlpha = 1;

  // Crisp 5-bar waveform icon.
  const bars = [10, 22, 30, 18, 12];
  const barW = 4;
  const gap = 4;
  const totalW = bars.length * barW + (bars.length - 1) * gap;
  let bx = cx - totalW / 2;
  ctx.fillStyle = accent;
  for (const h of bars) {
    roundedRectPath(ctx, bx, cy - h / 2, barW, h, 2);
    ctx.fill();
    bx += barW + gap;
  }
  ctx.restore();
}

function baseLyricFontSize(lineCount: number): number {
  if (lineCount <= 1) return 74;
  if (lineCount === 2) return 66;
  if (lineCount === 3) return 58;
  return 52;
}

/**
 * Renders a crisp `1080 × 1350` PNG Lyrics Card matching iOS `LyricsShareSheet.swift`.
 */
export async function renderLyricsCardPNG(opts: LyricsCardOptions): Promise<Blob> {
  const theme = LYRICS_CARD_THEME_MAP[opts.theme] ?? LYRICS_CARD_THEME_MAP.midnightCrimson;
  const cover = await loadCoverImage(opts.coverUrl);

  const canvas = document.createElement("canvas");
  canvas.width = CARD_W;
  canvas.height = CARD_H;
  const ctx = canvas.getContext("2d");
  if (!ctx) throw new Error("Canvas 2D context is not available");

  // 1. Background
  drawBackground(ctx, theme.id, cover);

  // 2. Header: Cover art + Title & Artist
  drawArtworkThumb(ctx, cover, theme);

  const textX = PAD + 156 + 36;
  const headerTextW = CARD_W - PAD - textX;

  ctx.save();
  ctx.textAlign = "left";
  ctx.textBaseline = "top";
  ctx.fillStyle = theme.primaryText;
  ctx.font = `700 46px ${SANS_FONT}`;
  const titleLines = wrapText(ctx, opts.title || "Untitled", headerTextW, 2);
  const titleLineH = 54;
  const artistLineH = 42;
  const headerBlockH = titleLines.length * titleLineH + 10 + artistLineH;
  let ty = PAD + Math.max(0, (156 - headerBlockH) / 2);

  for (const tl of titleLines) {
    ctx.fillText(tl, textX, ty);
    ty += titleLineH;
  }
  ty += 10;
  ctx.fillStyle = theme.secondaryText;
  ctx.font = `500 34px ${SANS_FONT}`;
  const artistLines = wrapText(ctx, opts.artist || "", headerTextW, 1);
  if (artistLines[0]) ctx.fillText(artistLines[0], textX, ty);
  ctx.restore();

  // 3. Quoted lyrics block (vertically centered in the middle region)
  const rawLines = opts.lines.map((l) => l.trim()).filter(Boolean).slice(0, 4);
  const displayLines = rawLines.length > 0 ? rawLines : [opts.title || "YTP Music"];
  const lyricFontFamily = theme.id === "vinylCream" ? SERIF_FONT : SANS_FONT;

  const middleTop = PAD + 156 + 56;
  const footerTop = CARD_H - PAD - 64;
  const maxMiddleH = footerTop - middleTop - 48;

  let fontSize = baseLyricFontSize(displayLines.length);
  let wrappedBlocks: string[][] = [];
  let lineHeight = 0;
  let blockGap = 28;
  let totalLyricsH = 0;
  const quoteH = 72;

  // Auto-fit font size down if very long lines would overflow the middle region.
  while (fontSize >= 32) {
    ctx.font = `700 ${fontSize}px ${lyricFontFamily}`;
    lineHeight = Math.round(fontSize * 1.24);
    blockGap = Math.round(fontSize * 0.44);
    wrappedBlocks = displayLines.map((l) => wrapText(ctx, l, CONTENT_W));
    const totalSubLines = wrappedBlocks.reduce((acc, b) => acc + b.length, 0);
    totalLyricsH =
      quoteH +
      blockGap +
      totalSubLines * lineHeight +
      Math.max(0, wrappedBlocks.length - 1) * blockGap;
    if (totalLyricsH <= maxMiddleH) break;
    fontSize -= 4;
  }

  let ly = middleTop + Math.max(0, (maxMiddleH - totalLyricsH) / 2);

  ctx.save();
  ctx.textAlign = "left";
  ctx.textBaseline = "top";

  // Decorative opening quote mark
  ctx.globalAlpha = 0.85;
  ctx.fillStyle = theme.accentColor;
  ctx.font = `900 112px ${lyricFontFamily}`;
  ctx.fillText("“", PAD - 4, ly - 18);
  ctx.globalAlpha = 1;
  ly += quoteH + blockGap * 0.6;

  ctx.fillStyle = theme.primaryText;
  ctx.font = `700 ${fontSize}px ${lyricFontFamily}`;
  for (let i = 0; i < wrappedBlocks.length; i++) {
    for (const sub of wrappedBlocks[i]) {
      ctx.fillText(sub, PAD, ly);
      ly += lineHeight;
    }
    if (i < wrappedBlocks.length - 1) ly += blockGap;
  }
  ctx.restore();

  // 4. Footer: YTP Music watermark + optional album
  const footerCenterY = CARD_H - PAD - 28;
  drawWaveformBadge(ctx, PAD + 28, footerCenterY, theme.accentColor);

  ctx.save();
  ctx.textAlign = "left";
  ctx.textBaseline = "middle";
  const fx = PAD + 56 + 18;
  const maxFooterW = CARD_W - PAD - fx;
  const album = opts.album?.trim();

  if (album) {
    ctx.fillStyle = theme.primaryText;
    ctx.globalAlpha = 0.92;
    ctx.font = `700 30px ${SANS_FONT}`;
    ctx.fillText("YTP Music", fx, footerCenterY - 13);

    ctx.globalAlpha = 1;
    ctx.fillStyle = theme.secondaryText;
    ctx.font = `500 22px ${SANS_FONT}`;
    const albumLine = wrapText(ctx, album, maxFooterW, 1)[0];
    if (albumLine) ctx.fillText(albumLine, fx, footerCenterY + 17);
  } else {
    ctx.fillStyle = theme.primaryText;
    ctx.globalAlpha = 0.92;
    ctx.font = `700 30px ${SANS_FONT}`;
    ctx.fillText("YTP Music", fx, footerCenterY);
  }
  ctx.restore();

  return new Promise<Blob>((resolve, reject) => {
    canvas.toBlob((blob) => {
      if (blob) resolve(blob);
      else reject(new Error("Failed to encode lyrics card PNG"));
    }, "image/png");
  });
}
