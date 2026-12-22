import { useCallback, useSyncExternalStore } from "react";

export type ArtworkOverrideEntry = {
  mode: "custom" | "original";
  url?: string;
  source?: string;
  updatedAt: number;
};

export type ArtworkOverridesMap = Record<string, ArtworkOverrideEntry>;

export type ArtworkSourceId = "plex" | "itunes" | "deezer" | "coverart" | "lastfm" | "youtube";

export type ArtworkSourcePref = {
  id: ArtworkSourceId;
  on: boolean;
};

/** Default provider priority order matching iOS `ArtworkSources.defaultOrder`. */
export const DEFAULT_ARTWORK_SOURCES: readonly ArtworkSourceId[] = [
  "plex",
  "itunes",
  "deezer",
  "coverart",
  "lastfm",
  "youtube",
] as const;

export const ARTWORK_SOURCE_LABELS: Record<ArtworkSourceId, { title: string; shortTitle: string; detail: string }> = {
  plex: { title: "Plex library", shortTitle: "Plex", detail: "Covers from your own Plex music library" },
  itunes: { title: "Apple Music (iTunes)", shortTitle: "iTunes", detail: "High-resolution covers, no account needed" },
  deezer: { title: "Deezer", shortTitle: "Deezer", detail: "Large covers, no account needed" },
  coverart: { title: "Cover Art Archive", shortTitle: "Cover Art", detail: "MusicBrainz and the Cover Art Archive" },
  lastfm: { title: "Last.fm", shortTitle: "Last.fm", detail: "Needs your Last.fm API key" },
  youtube: { title: "YouTube thumbnail", shortTitle: "YouTube", detail: "Always the last resort" },
};

const OVERRIDES_CACHE_KEY = "ytp.artworkOverrides.v1";
const SOURCES_PREF_KEY = "ytp.artworkSources.v1";

function isArtworkSourceId(v: unknown): v is ArtworkSourceId {
  return typeof v === "string" && (DEFAULT_ARTWORK_SOURCES as readonly string[]).includes(v);
}

function repairSources(raw: unknown): ArtworkSourcePref[] {
  const out: ArtworkSourcePref[] = [];
  const seen = new Set<ArtworkSourceId>();
  if (Array.isArray(raw)) {
    for (const item of raw) {
      if (item && typeof item === "object" && isArtworkSourceId((item as ArtworkSourcePref).id)) {
        const id = (item as ArtworkSourcePref).id;
        if (!seen.has(id)) {
          seen.add(id);
          out.push({ id, on: id === "youtube" ? true : Boolean((item as ArtworkSourcePref).on) });
        }
      }
    }
  }
  for (const id of DEFAULT_ARTWORK_SOURCES) {
    if (!seen.has(id)) {
      seen.add(id);
      out.push({ id, on: true });
    }
  }
  return out;
}

function loadOverridesCache(): ArtworkOverridesMap {
  if (typeof localStorage === "undefined") return {};
  try {
    const raw = localStorage.getItem(OVERRIDES_CACHE_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    return parsed as ArtworkOverridesMap;
  } catch {
    return {};
  }
}

function saveOverridesCache(map: ArtworkOverridesMap) {
  if (typeof localStorage === "undefined") return;
  try {
    localStorage.setItem(OVERRIDES_CACHE_KEY, JSON.stringify(map));
  } catch {
    // Private mode or quota exceeded.
  }
}

function loadSourcesPref(): ArtworkSourcePref[] {
  if (typeof localStorage === "undefined") return repairSources(null);
  try {
    const raw = localStorage.getItem(SOURCES_PREF_KEY);
    return repairSources(raw ? JSON.parse(raw) : null);
  } catch {
    return repairSources(null);
  }
}

function saveSourcesPref(list: ArtworkSourcePref[]) {
  if (typeof localStorage === "undefined") return;
  try {
    localStorage.setItem(SOURCES_PREF_KEY, JSON.stringify(list));
  } catch {
    // Private mode or quota exceeded.
  }
}

let overridesMap: ArtworkOverridesMap = loadOverridesCache();
let artworkSources: ArtworkSourcePref[] = loadSourcesPref();

const overrideListeners = new Set<() => void>();
const sourceListeners = new Set<() => void>();

function emitOverrides() {
  saveOverridesCache(overridesMap);
  for (const l of overrideListeners) l();
}

function emitSources() {
  saveSourcesPref(artworkSources);
  for (const l of sourceListeners) l();
}

function subscribeOverrides(listener: () => void): () => void {
  overrideListeners.add(listener);
  return () => overrideListeners.delete(listener);
}

function subscribeSources(listener: () => void): () => void {
  sourceListeners.add(listener);
  return () => sourceListeners.delete(listener);
}

// ---- Artwork Overrides API ----------------------------------------------------------------

/** Replaces the cached server `artwork_overrides` map. */
export function setArtworkOverridesMap(map: ArtworkOverridesMap): void {
  overridesMap = { ...map };
  emitOverrides();
}

/** Sets or updates a single track's artwork override locally. */
export function setArtworkOverrideLocal(videoId: string, entry: ArtworkOverrideEntry): void {
  overridesMap = { ...overridesMap, [videoId]: entry };
  emitOverrides();
}

/** Clears a single track's artwork override locally. */
export function clearArtworkOverrideLocal(videoId: string): void {
  if (!Object.prototype.hasOwnProperty.call(overridesMap, videoId)) return;
  const next = { ...overridesMap };
  delete next[videoId];
  overridesMap = next;
  emitOverrides();
}

/** Returns the cached artwork override for `videoId`, if any. */
export function getArtworkOverride(videoId: string): ArtworkOverrideEntry | undefined {
  return overridesMap[videoId];
}

/** Returns the full cached artwork overrides map. */
export function getArtworkOverridesMap(): ArtworkOverridesMap {
  return overridesMap;
}

/** React hook subscribing to the artwork override for a specific `videoId`. */
export function useArtworkOverride(videoId: string | null | undefined): ArtworkOverrideEntry | undefined {
  const getSnapshot = useCallback(
    () => (videoId ? overridesMap[videoId] : undefined),
    [videoId],
  );
  return useSyncExternalStore(subscribeOverrides, getSnapshot, getSnapshot);
}

/** React hook subscribing to the full artwork overrides map. */
export function useArtworkOverridesMap(): ArtworkOverridesMap {
  return useSyncExternalStore(subscribeOverrides, getArtworkOverridesMap, getArtworkOverridesMap);
}

// ---- Artwork Provider Order Pref ----------------------------------------------------------

/** Returns the ordered artwork provider preference list. */
export function getArtworkSources(): ArtworkSourcePref[] {
  return artworkSources;
}

/** Updates and persists the artwork provider order & toggles (YouTube is always kept enabled). */
export function setArtworkSources(sources: ArtworkSourcePref[]): void {
  artworkSources = repairSources(sources);
  emitSources();
}

/** React hook subscribing to the artwork provider priority order preference. */
export function useArtworkSources(): ArtworkSourcePref[] {
  return useSyncExternalStore(subscribeSources, getArtworkSources, getArtworkSources);
}
