import { useSyncExternalStore } from "react";
import type { Track } from "./api";

export type OfflineItem = {
  track: Track;
  bytes: number;
  mimeType: string;
  downloadedAt: number;
};

export type DownloadStatus = "queued" | "downloading" | "downloaded" | "failed";

export type DownloadTask = {
  videoId: string;
  track: Track;
  status: DownloadStatus;
  /** Progress from `0` to `1`. */
  progress: number;
  bytesReceived: number;
  bytesTotal: number | null;
  error?: string;
};

export type OfflineDownloadsSnapshot = {
  offlineMode: boolean;
  items: OfflineItem[];
  tasks: Record<string, DownloadTask>;
  totalBytes: number;
  downloadedCount: number;
};

const CACHE_NAME = "ytp-offline-audio-v1";
const INDEX_KEY = "ytp.offline.v1";
const OFFLINE_MODE_KEY = "ytp.offlineMode";
const MAX_CONCURRENT = 2;

function cacheKeyUrl(videoId: string): string {
  const origin =
    typeof location !== "undefined" && location.origin && location.origin !== "null"
      ? location.origin
      : "https://ytp.local";
  return `${origin}/__ytp_offline_audio__/${encodeURIComponent(videoId)}`;
}

/** True when the browser exposes the Cache Storage API (requires HTTPS or localhost). */
export function isOfflineStorageSupported(): boolean {
  return typeof caches !== "undefined" && typeof caches.open === "function";
}

function loadIndex(): Map<string, OfflineItem> {
  const map = new Map<string, OfflineItem>();
  if (typeof localStorage === "undefined") return map;
  try {
    const raw = localStorage.getItem(INDEX_KEY);
    if (!raw) return map;
    const parsed = JSON.parse(raw) as unknown;
    if (Array.isArray(parsed)) {
      for (const entry of parsed) {
        if (entry && typeof entry === "object" && entry.track?.videoId) {
          map.set(entry.track.videoId, entry as OfflineItem);
        }
      }
    }
  } catch {
    // Corrupted index: start fresh.
  }
  return map;
}

function saveIndex(map: Map<string, OfflineItem>) {
  if (typeof localStorage === "undefined") return;
  try {
    localStorage.setItem(INDEX_KEY, JSON.stringify([...map.values()]));
  } catch {
    // Private browsing or quota exceeded.
  }
}

function loadOfflineMode(): boolean {
  if (typeof localStorage === "undefined") return false;
  try {
    return localStorage.getItem(OFFLINE_MODE_KEY) === "1";
  } catch {
    return false;
  }
}

const itemsMap = loadIndex();
let offlineMode = loadOfflineMode();
const tasksMap = new Map<string, DownloadTask>();
const activeBlobUrls = new Map<string, string>();

type PendingJob = {
  videoId: string;
  track: Track;
  streamUrl: string;
  controller: AbortController;
  promise: Promise<OfflineItem>;
  resolve: (item: OfflineItem) => void;
  reject: (err: unknown) => void;
};

const pendingQueue: PendingJob[] = [];
const activeJobs = new Map<string, PendingJob>();
const allJobs = new Map<string, PendingJob>();

const listeners = new Set<() => void>();

function buildSnapshot(): OfflineDownloadsSnapshot {
  const items = [...itemsMap.values()].sort((a, b) => b.downloadedAt - a.downloadedAt);
  let totalBytes = 0;
  for (const it of items) totalBytes += it.bytes;
  const tasks: Record<string, DownloadTask> = {};
  for (const [id, task] of tasksMap) tasks[id] = task;
  return {
    offlineMode,
    items,
    tasks,
    totalBytes,
    downloadedCount: items.length,
  };
}

let snapshot: OfflineDownloadsSnapshot = buildSnapshot();

function emit() {
  snapshot = buildSnapshot();
  for (const l of listeners) l();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

// ---- Offline Mode -------------------------------------------------------------------------

export function isOfflineMode(): boolean {
  return offlineMode;
}

export function setOfflineMode(on: boolean): void {
  const next = Boolean(on);
  if (offlineMode === next) return;
  offlineMode = next;
  if (typeof localStorage !== "undefined") {
    try {
      localStorage.setItem(OFFLINE_MODE_KEY, next ? "1" : "0");
    } catch {
      // Ignore storage errors.
    }
  }
  emit();
}

// ---- Query helpers ------------------------------------------------------------------------

export function isDownloaded(videoId: string): boolean {
  return itemsMap.has(videoId);
}

export function getOfflineItem(videoId: string): OfflineItem | undefined {
  return itemsMap.get(videoId);
}

/**
 * Reads a downloaded track from Cache Storage and returns a playable `blob:` URL,
 * or `null` if the track is not cached locally.
 */
export async function getOfflineBlobUrl(videoId: string): Promise<string | null> {
  const cachedUrl = activeBlobUrls.get(videoId);
  if (cachedUrl) return cachedUrl;
  if (!isOfflineStorageSupported()) return null;
  try {
    const cache = await caches.open(CACHE_NAME);
    const res = await cache.match(cacheKeyUrl(videoId));
    if (!res) {
      // Index was out of sync with cache storage; clean up stale entry.
      if (itemsMap.delete(videoId)) {
        saveIndex(itemsMap);
        emit();
      }
      return null;
    }
    const blob = await res.blob();
    const url = URL.createObjectURL(blob);
    activeBlobUrls.set(videoId, url);
    return url;
  } catch {
    return null;
  }
}

/** Revokes a previously generated offline `blob:` URL to free memory. */
export function revokeOfflineBlobUrl(videoId: string): void {
  const url = activeBlobUrls.get(videoId);
  if (!url) return;
  URL.revokeObjectURL(url);
  activeBlobUrls.delete(videoId);
}

// ---- Download queue -----------------------------------------------------------------------

function drainQueue() {
  while (activeJobs.size < MAX_CONCURRENT && pendingQueue.length > 0) {
    const job = pendingQueue.shift()!;
    if (job.controller.signal.aborted) {
      allJobs.delete(job.videoId);
      continue;
    }
    activeJobs.set(job.videoId, job);
    void runJob(job);
  }
}

async function runJob(job: PendingJob) {
  const { videoId, track, streamUrl, controller } = job;
  tasksMap.set(videoId, {
    videoId,
    track,
    status: "downloading",
    progress: 0,
    bytesReceived: 0,
    bytesTotal: null,
  });
  emit();

  try {
    if (!isOfflineStorageSupported()) {
      throw new Error("Offline downloads require HTTPS or localhost (Cache Storage unavailable)");
    }

    const res = await fetch(streamUrl, {
      signal: controller.signal,
      credentials: "same-origin",
    });
    if (!res.ok) {
      throw new Error(`Download failed (${res.status})`);
    }

    const mimeType = res.headers.get("content-type") || "audio/mp4";
    const clHeader = res.headers.get("content-length");
    const bytesTotal = clHeader && Number(clHeader) > 0 ? Number(clHeader) : null;

    let blob: Blob;
    if (res.body && typeof res.body.getReader === "function") {
      const reader = res.body.getReader();
      const chunks: BlobPart[] = [];
      let bytesReceived = 0;
      let lastEmitAt = 0;
      let lastProgress = 0;

      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (value) {
          chunks.push(value);
          bytesReceived += value.byteLength;
          const progress = bytesTotal ? Math.min(0.99, bytesReceived / bytesTotal) : 0;
          const now = Date.now();
          if (now - lastEmitAt >= 120 || progress - lastProgress >= 0.02) {
            lastEmitAt = now;
            lastProgress = progress;
            tasksMap.set(videoId, {
              videoId,
              track,
              status: "downloading",
              progress,
              bytesReceived,
              bytesTotal,
            });
            emit();
          }
        }
      }
      blob = new Blob(chunks, { type: mimeType });
    } else {
      const buf = await res.arrayBuffer();
      blob = new Blob([buf], { type: mimeType });
    }

    if (controller.signal.aborted) {
      throw new DOMException("Aborted", "AbortError");
    }

    const cache = await caches.open(CACHE_NAME);
    const cacheResp = new Response(blob, {
      status: 200,
      headers: {
        "content-type": mimeType,
        "content-length": String(blob.size),
      },
    });
    await cache.put(cacheKeyUrl(videoId), cacheResp);

    const item: OfflineItem = {
      track,
      bytes: blob.size,
      mimeType,
      downloadedAt: Date.now(),
    };
    itemsMap.set(videoId, item);
    saveIndex(itemsMap);

    tasksMap.set(videoId, {
      videoId,
      track,
      status: "downloaded",
      progress: 1,
      bytesReceived: blob.size,
      bytesTotal: blob.size,
    });
    emit();
    job.resolve(item);
  } catch (err) {
    const isAbort = (err as { name?: string })?.name === "AbortError" || controller.signal.aborted;
    if (isAbort) {
      tasksMap.delete(videoId);
      emit();
    } else {
      const message = err instanceof Error ? err.message : "Download failed";
      tasksMap.set(videoId, {
        videoId,
        track,
        status: "failed",
        progress: 0,
        bytesReceived: 0,
        bytesTotal: null,
        error: message,
      });
      emit();
    }
    job.reject(err);
  } finally {
    activeJobs.delete(videoId);
    allJobs.delete(videoId);
    drainQueue();
  }
}

/**
 * Enqueues a track for offline download into Cache Storage (max 2 concurrent downloads).
 * Resolves with the saved `OfflineItem`.
 */
export function downloadTrack(track: Track, streamUrl: string): Promise<OfflineItem> {
  const existing = itemsMap.get(track.videoId);
  if (existing) {
    tasksMap.set(track.videoId, {
      videoId: track.videoId,
      track: existing.track,
      status: "downloaded",
      progress: 1,
      bytesReceived: existing.bytes,
      bytesTotal: existing.bytes,
    });
    emit();
    return Promise.resolve(existing);
  }

  const inflight = allJobs.get(track.videoId);
  if (inflight) return inflight.promise;

  const controller = new AbortController();
  let resolve!: (item: OfflineItem) => void;
  let reject!: (err: unknown) => void;
  const promise = new Promise<OfflineItem>((res, rej) => {
    resolve = res;
    reject = rej;
  });

  const job: PendingJob = {
    videoId: track.videoId,
    track,
    streamUrl,
    controller,
    promise,
    resolve,
    reject,
  };

  allJobs.set(track.videoId, job);
  pendingQueue.push(job);
  tasksMap.set(track.videoId, {
    videoId: track.videoId,
    track,
    status: "queued",
    progress: 0,
    bytesReceived: 0,
    bytesTotal: null,
  });
  emit();
  drainQueue();
  return promise;
}

/** Cancels a queued or in-progress download. */
export function cancelDownload(videoId: string): void {
  const job = allJobs.get(videoId);
  if (job) {
    const idx = pendingQueue.indexOf(job);
    if (idx !== -1) pendingQueue.splice(idx, 1);
    job.controller.abort();
    allJobs.delete(videoId);
    activeJobs.delete(videoId);
    job.reject(new DOMException("Aborted", "AbortError"));
  }
  if (tasksMap.delete(videoId)) {
    emit();
  }
  drainQueue();
}

/** Removes a downloaded track from Cache Storage and the local index (cancelling if in progress). */
export async function removeDownload(videoId: string): Promise<void> {
  cancelDownload(videoId);
  revokeOfflineBlobUrl(videoId);
  itemsMap.delete(videoId);
  tasksMap.delete(videoId);
  saveIndex(itemsMap);
  emit();

  if (isOfflineStorageSupported()) {
    try {
      const cache = await caches.open(CACHE_NAME);
      await cache.delete(cacheKeyUrl(videoId));
    } catch {
      // Ignore cache deletion errors.
    }
  }
}

/** Downloads a list of tracks (deduplicated by `videoId`) through the concurrent download queue. */
export async function downloadCollection(
  tracks: Track[],
  getUrl: (track: Track) => string,
): Promise<void> {
  const seen = new Set<string>();
  const promises: Promise<OfflineItem>[] = [];
  for (const track of tracks) {
    if (!track.videoId || seen.has(track.videoId)) continue;
    seen.add(track.videoId);
    if (itemsMap.has(track.videoId)) continue;
    promises.push(downloadTrack(track, getUrl(track)));
  }
  await Promise.allSettled(promises);
}

/** Cancels all active downloads and clears every cached offline audio file and metadata record. */
export async function clearAllDownloads(): Promise<void> {
  for (const job of [...allJobs.values()]) {
    job.controller.abort();
    job.reject(new DOMException("Aborted", "AbortError"));
  }
  pendingQueue.length = 0;
  activeJobs.clear();
  allJobs.clear();
  tasksMap.clear();
  itemsMap.clear();

  for (const url of activeBlobUrls.values()) {
    URL.revokeObjectURL(url);
  }
  activeBlobUrls.clear();

  saveIndex(itemsMap);
  emit();

  if (isOfflineStorageSupported()) {
    try {
      await caches.delete(CACHE_NAME);
    } catch {
      // Ignore cache deletion errors.
    }
  }
}

export function getOfflineDownloadsSnapshot(): OfflineDownloadsSnapshot {
  return snapshot;
}

/** React hook returning `{ offlineMode, items, tasks, totalBytes, downloadedCount }`. */
export function useOfflineDownloads(): OfflineDownloadsSnapshot {
  return useSyncExternalStore(subscribe, getOfflineDownloadsSnapshot, getOfflineDownloadsSnapshot);
}
