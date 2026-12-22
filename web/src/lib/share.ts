import type { Track } from "./api";

export type ShareItemOptions = {
  title?: string;
  text?: string;
  url?: string;
};

export type ShareItemResult = "shared" | "copied" | "cancelled";
export type ShareBlobResult = "shared" | "downloaded";

const YOUTUBE_ID_RE = /^[A-Za-z0-9_-]{11}$/;

function appOrigin(): string {
  if (typeof location !== "undefined" && location.origin && location.origin !== "null") {
    return location.origin;
  }
  return "";
}

async function copyTextFallback(content: string): Promise<boolean> {
  if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(content);
      return true;
    } catch {
      // Fall through to legacy textarea copy (needed on non-HTTPS LAN / Tailscale origins).
    }
  }
  if (typeof document === "undefined") return false;
  try {
    const ta = document.createElement("textarea");
    ta.value = content;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.top = "-9999px";
    ta.style.left = "-9999px";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.focus();
    ta.select();
    const ok = document.execCommand("copy");
    document.body.removeChild(ta);
    return ok;
  } catch {
    return false;
  }
}

/**
 * Shares an item via the Web Share API when available, falling back to copying the link/text
 * to the clipboard (with a `<textarea>` fallback for plain HTTP origins).
 */
export async function shareItem({ title, text, url }: ShareItemOptions): Promise<ShareItemResult> {
  if (typeof navigator !== "undefined" && typeof navigator.share === "function") {
    const payload: ShareData = {};
    if (title) payload.title = title;
    if (text) payload.text = text;
    if (url) payload.url = url;
    try {
      await navigator.share(payload);
      return "shared";
    } catch (err) {
      if ((err as { name?: string })?.name === "AbortError") {
        return "cancelled";
      }
      // Fall through to clipboard copy on NotAllowedError / TypeError / unsupported desktop share.
    }
  }

  const parts = [text || title, url].filter((p): p is string => Boolean(p && p.trim()));
  const copyStr = url && (!text || text === title) ? (parts.length > 1 ? parts.join("\n") : url) : parts.join("\n");
  if (copyStr) {
    await copyTextFallback(copyStr);
  }
  return "copied";
}

function triggerDownload(blob: Blob, filename: string) {
  if (typeof document === "undefined") return;
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  a.rel = "noopener";
  a.style.display = "none";
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(() => URL.revokeObjectURL(url), 10_000);
}

/**
 * Shares a file blob (e.g. a rendered Lyrics Card PNG) via `navigator.share({ files })`,
 * falling back to triggering a browser file download (`<a download>`).
 */
export async function shareBlobFile(
  blob: Blob,
  filename: string,
  title: string,
): Promise<ShareBlobResult> {
  if (
    typeof navigator !== "undefined" &&
    typeof navigator.share === "function" &&
    typeof File !== "undefined"
  ) {
    try {
      const file = new File([blob], filename, { type: blob.type || "application/octet-stream" });
      const data: ShareData = { files: [file], title };
      if (!navigator.canShare || navigator.canShare(data)) {
        await navigator.share(data);
        return "shared";
      }
    } catch (err) {
      if ((err as { name?: string })?.name === "AbortError") {
        return "shared";
      }
      // NotAllowedError (async canvas losing user gesture on Safari) or unsupported: download instead.
    }
  }

  triggerDownload(blob, filename);
  return "downloaded";
}

// ---- URL Builders (matching iOS ShareService.swift & web App.tsx routes) ------------------

export function trackShareUrl(track: Track): string {
  if (YOUTUBE_ID_RE.test(track.videoId)) {
    return `https://music.youtube.com/watch?v=${encodeURIComponent(track.videoId)}`;
  }
  const q = `${track.title} ${track.artist}`.trim();
  return `${appOrigin()}/search?q=${encodeURIComponent(q)}`;
}

export function artistShareUrl(id: string | null | undefined, name: string): string {
  const trimmed = id?.trim();
  if (trimmed) {
    if (trimmed.startsWith("UC")) {
      return `https://music.youtube.com/channel/${encodeURIComponent(trimmed)}`;
    }
    return `${appOrigin()}/artist/${encodeURIComponent(trimmed)}`;
  }
  return `${appOrigin()}/artist?name=${encodeURIComponent(name.trim())}`;
}

export function collectionShareUrl(id: string, title?: string): string {
  const trimmed = id.trim();
  if (trimmed.startsWith("MPRE") || trimmed.startsWith("OLAK")) {
    return `https://music.youtube.com/browse/${encodeURIComponent(trimmed)}`;
  }
  if (trimmed.startsWith("PL") || trimmed.startsWith("VL")) {
    const listId = trimmed.startsWith("VL") ? trimmed.slice(2) : trimmed;
    return `https://music.youtube.com/playlist?list=${encodeURIComponent(listId)}`;
  }
  const qs = title?.trim() ? `?title=${encodeURIComponent(title.trim())}` : "";
  return `${appOrigin()}/collection/${encodeURIComponent(trimmed)}${qs}`;
}

export function playlistShareUrl(id: number | string, name?: string): string {
  const str = String(id).trim();
  if (str.startsWith("PL") || str.startsWith("VL")) {
    const listId = str.startsWith("VL") ? str.slice(2) : str;
    return `https://music.youtube.com/playlist?list=${encodeURIComponent(listId)}`;
  }
  const qs = name?.trim() ? `?name=${encodeURIComponent(name.trim())}` : "";
  return `${appOrigin()}/playlists/${encodeURIComponent(str)}${qs}`;
}
