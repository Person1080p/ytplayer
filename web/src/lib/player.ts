// Audio engine. The queue lives on the server (shared by all devices); this module
// owns the <audio> elements on *this* device, follows the queue's current item,
// reports listening progress (scrobbles / YouTube history) and drives the Media Session.
//
// Direct mode streams `/api/stream/:id` by URL (with Range/seeking).
// In-page tailnet mode can't hand a URL to <audio>, so each track is downloaded over
// the tailnet into a Blob, and the next track is prefetched — which also keeps
// auto-advance working while iOS has the app in the background.
//
// Two elements, where the browser allows it: once the current song has finished loading,
// the next song in the queue loads into the spare element, and moving on just switches
// elements (no request to wait for). The same pair does crossfades. iOS ignores
// `volume` and only lets an element that has already played auto-advance in the
// background, so there a single element is kept and only the download is done ahead.

import {
  api,
  bumpSourceRev,
  fetchAudio,
  hlsUrl,
  randomId,
  streamUrl,
  type AudioSource,
  type InsertAt,
  type Queue,
  type QueueItem,
  type RepeatMode,
  type SourceInfo,
  type Track,
} from "./api";
import { attachAudioElements, getAudioEffectsState, resumeAudioContext, setTrackLoudnessDb } from "./audioEffects";
import { invalidateLocal, localUrl, needsDecision, prepareLocal, skipLocal } from "./localFolder";
import { getOfflineBlobUrl, isDownloaded, isOfflineMode } from "./offlineDownloads";
import { configureSleepTimer, getSleepTimerSnapshot, onTrackEndedForSleepTimer } from "./sleepTimer";
import { refreshArtworkOverrides, useStore } from "./store";
import { apiFetch, detectConnection, isTailnet } from "./transport";
import { loadProfile } from "./profile";
import { opusOk, qualityBudget, reportSpeed, reportStall } from "./quality";

function makeAudio() {
  const a = new Audio();
  a.preload = "auto";
  (a as HTMLAudioElement & { playsInline?: boolean }).playsInline = true;
  return a;
}
const els = [makeAudio(), makeAudio()];
attachAudioElements(els);
/** The element playing the current queue item. */
let audio = els[0];
const spareEl = () => (audio === els[0] ? els[1] : els[0]);

/** Whether this browser lets pages change volume (iOS doesn't): needed for crossfades. */
export const crossfadeSupported = (() => {
  const a = new Audio();
  a.volume = 0.5;
  return Math.abs(a.volume - 0.5) < 0.01;
})();
/** Preload into the spare element and switch on track change (see the header comment). */
const dual = crossfadeSupported;

// ---- crossfade setting (per device) ------------------------------------------------------

const CROSSFADE_KEY = "ytp.crossfade";
export const CROSSFADE_MAX = 12;
function readCrossfade() {
  try {
    const n = Number(localStorage.getItem(CROSSFADE_KEY));
    return isFinite(n) ? Math.max(0, Math.min(CROSSFADE_MAX, n)) : 0;
  } catch {
    return 0;
  }
}
let crossfade = readCrossfade();
export const getCrossfade = () => crossfade;
export function setCrossfade(seconds: number) {
  crossfade = Math.max(0, Math.min(CROSSFADE_MAX, seconds));
  try {
    localStorage.setItem(CROSSFADE_KEY, String(crossfade));
  } catch {
    /* private mode: keep it for this session */
  }
}

// ---- volume (per device) ------------------------------------------------------------------

const VOLUME_KEY = "ytp.volume";
/**
 * Whether this device gets a volume slider. Phones and tablets (touch only) always play at full
 * volume and leave the level to their volume buttons; iOS ignores page volume anyway.
 */
export const volumeAdjustable =
  crossfadeSupported && !(typeof matchMedia === "function" && matchMedia("(hover: none) and (pointer: coarse)").matches);
function readVolume() {
  if (!volumeAdjustable) return 1;
  try {
    const raw = localStorage.getItem(VOLUME_KEY);
    const n = raw == null ? 1 : Number(raw);
    return isFinite(n) ? Math.max(0, Math.min(1, n)) : 1;
  } catch {
    return 1;
  }
}
/** Master volume, 0–1. Element volumes (crossfades included) are scaled by it. */
let volume = readVolume();
/** Sleep timer fade-out multiplier, 0–1 (1 when not fading). */
let sleepFadeFactor = 1;
const effectiveVolume = () => Math.max(0, Math.min(1, volume * sleepFadeFactor));
for (const el of els) el.volume = effectiveVolume();
useStore.setState({ volume });
export function setVolume(v: number) {
  if (!volumeAdjustable) return;
  volume = Math.max(0, Math.min(1, v));
  try {
    localStorage.setItem(VOLUME_KEY, String(volume));
  } catch {
    /* private mode: keep it for this session */
  }
  useStore.setState({ volume });
  // A running crossfade picks the new level up on its next step.
  if (!fade) audio.volume = effectiveVolume();
}
function setSleepFadeFactor(f: number) {
  sleepFadeFactor = Math.max(0, Math.min(1, f));
  if (!crossfadeSupported) return;
  if (!fade) audio.volume = effectiveVolume();
}

// ---- resume playback position (per profile, per device) ----------------------------------

type SavedResumePos = { uid: string; videoId: string; time: number; at: number };
const RESUME_POS_PREFIX = "ytp.resumePos.";
let lastResumeSaveAt = 0;
let pendingSeek: { videoId: string; time: number; retries: number } | null = null;

function resumeKey(profile?: string) {
  return `${RESUME_POS_PREFIX}${profile || followedProfile || "main"}`;
}

function readSavedResumePos(profile?: string): SavedResumePos | null {
  try {
    const raw = localStorage.getItem(resumeKey(profile));
    if (!raw) return null;
    const p = JSON.parse(raw) as Partial<SavedResumePos>;
    if (typeof p.uid === "string" && typeof p.videoId === "string" && typeof p.time === "number" && isFinite(p.time)) {
      return { uid: p.uid, videoId: p.videoId, time: p.time, at: typeof p.at === "number" ? p.at : 0 };
    }
    return null;
  } catch {
    return null;
  }
}

function saveResumePos(force = false) {
  const now = Date.now();
  if (!force && now - lastResumeSaveAt < 5000) return;
  const q = get().queue;
  const cur = current();
  if (!q || !cur || cur.uid !== loadedUid || pending || isSilent()) return;
  const t = audio.currentTime;
  if (!isFinite(t) || t < 1) return;
  lastResumeSaveAt = now;
  const payload: SavedResumePos = { uid: cur.uid, videoId: cur.track.videoId, time: t, at: now };
  try {
    localStorage.setItem(resumeKey(q.profile), JSON.stringify(payload));
  } catch {
    /* private mode or quota exceeded */
  }
}

function clearSavedResumePos(profile?: string) {
  try {
    localStorage.removeItem(resumeKey(profile ?? get().queue?.profile));
  } catch {
    /* ignore */
  }
}

function tryApplyPendingSeek(el: HTMLAudioElement) {
  const ps = pendingSeek;
  if (!ps || el !== audio || activeVideoId !== ps.videoId || isSilentEl(el)) return;
  if (el.readyState < 1) return;
  const dur = el.duration;
  const target = isFinite(dur) && dur > 1 ? Math.min(ps.time, dur - 0.5) : ps.time;
  if (target <= 0.5) {
    pendingSeek = null;
    return;
  }
  if (Math.abs(el.currentTime - target) <= 1.5) {
    pendingSeek = null;
    return;
  }
  const canSeekNow = seekableAt(el, target) || el.readyState >= 3;
  if (!canSeekNow && ps.retries < 3) {
    ps.retries++;
    return;
  }
  pendingSeek = null;
  quiet();
  try {
    el.currentTime = target;
    seekTarget = { el, t: target };
    set({ position: target });
  } catch {
    /* ignore unseekable stream */
  }
}

let loadedUid: string | null = null;
/** Track primed synchronously inside a user gesture, before the server confirmed the queue change. */
let pendingVideoId: string | null = null;
let sessionId = "";
let sessionTrack: Track | null = null;
let lastReportAt = 0;
/** Recoveries tried after the current song failed: 0 none, 1 reloaded at the same spot, 2 yt-dlp's pipe. */
let recoveries = 0;
/** Songs skipped in a row because nothing could play them (reset by a song that plays, or the user). */
let failedInARow = 0;
/** After this many, stop instead of running through the whole queue (and asking YouTube for each). */
const MAX_FAILED_IN_A_ROW = 3;
let loadToken = 0;
let warmTimer: ReturnType<typeof setTimeout> | undefined;
/** Video id the active element has loaded (set once its audio is actually in place). */
let activeVideoId: string | null = null;
/** What's loaded (or loading) in the spare element. `ready` is false while a tailnet download runs. */
let spare: { el: HTMLAudioElement; videoId: string; key: string; ready: boolean; source?: AudioSource | null } | null = null;

// ---- per-element stream info and speed measurement ----------------------------------------

/**
 * Measures how fast an element's stream downloads, as seconds of audio per second of real time,
 * from the moment audio starts arriving (so the server's own YouTube/Plex lookup isn't counted).
 * Times the stream's bitrate, that's the speed of the connection to the server.
 */
type Meter = { start: number; base: number; lastEnd: number; lastT: number; done: boolean; ratio?: number };
type ElInfo = { videoId: string; url: string; kbps: number | null; meter: Meter | null };
const info = new Map<HTMLAudioElement, ElInfo>();

function assign(el: HTMLAudioElement, videoId: string, url: string, kbps: number | null = null) {
  info.set(el, { videoId, url, kbps, meter: null });
}

/** End of the loaded range that starts at the beginning of the track. */
function loadedFromStart(el: HTMLAudioElement) {
  const b = el.buffered;
  for (let i = 0; i < b.length; i++) if (b.start(i) <= 0.5) return b.end(i);
  return 0;
}

function startMeter(el: HTMLAudioElement) {
  const i = info.get(el);
  if (!i || i.url.startsWith("blob:") || isSilentEl(el)) return; // blobs are measured as they download
  const now = performance.now();
  const base = loadedFromStart(el);
  i.meter = { start: now, base, lastEnd: base, lastT: now, done: false };
}

function measure(el: HTMLAudioElement, final: boolean) {
  const i = info.get(el);
  const m = i?.meter;
  if (!i || !m || m.done) return;
  const end = loadedFromStart(el);
  const now = performance.now();
  if (end > m.lastEnd + 0.01) {
    m.lastEnd = end;
    m.lastT = now;
  }
  const full = isFinite(el.duration) && end >= el.duration - 1;
  // On a slow link don't wait for the whole song: 15 s of audio over 5+ s is enough to judge.
  const enough = m.lastEnd - m.base >= 15 && (m.lastT - m.start) / 1000 >= 5;
  if (!full && !final && !enough) return;
  m.done = true;
  const audioSecs = m.lastEnd - m.base;
  const wallSecs = (m.lastT - m.start) / 1000;
  if (audioSecs < 15 || wallSecs < 0.3) return; // too little to judge, or it came from the cache
  m.ratio = audioSecs / wallSecs;
  if (i.kbps) reportSpeed(m.ratio * i.kbps);
}

/** The stream's bitrate arrived (from `/source`): record it, and finish a pending measurement. */
function setKbps(el: HTMLAudioElement, videoId: string, kbps: number | null) {
  const i = info.get(el);
  if (!i || i.videoId !== videoId) return;
  i.kbps = kbps;
  if (kbps && i.meter?.ratio) reportSpeed(i.meter.ratio * kbps);
  if (el === audio) set({ streamKbps: kbps });
}

/** When the server couldn't say (its lookup failed): the usual bitrate for the source and budget. */
function typicalKbps(source: AudioSource): number | null {
  if (source === "cache") return 192;
  if (source !== "youtube") return null;
  const b = qualityBudget();
  // Without Opus, YouTube is always AAC 140 (the server avoids HE-AAC, which Safari mistimes).
  return !opusOk || b == null || b >= 128 ? 130 : b >= 64 ? 66 : 50;
}

/** Browsers that play HLS themselves (Safari). */
const nativeHls = (() => {
  try {
    return new Audio().canPlayType("application/vnd.apple.mpegurl") !== "";
  } catch {
    return false;
  }
})();
/** Songs whose HLS playlist failed this session: they use the plain stream. */
const hlsFailed = new Set<string>();
/** Where the server last said each song plays from (`/source`). */
const knownSource = new Map<string, AudioSource>();
/** Measured track loudness (LUFS) returned by `/source`. */
const knownLoudness = new Map<string, number | null>();

/**
 * Safari plays YouTube songs from an HLS playlist of the file (`hlsUrl`): read as a plain file it
 * misjudges the length (twice the real one, the rest silence) and reads a long song's whole file
 * before starting. It needs to know the source first: other sources play their file directly.
 */
const hlsWanted = () => nativeHls && !opusOk && !isTailnet();

/** How this device plays server songs, and why (Settings → This device). */
export function playbackMode(): string {
  if (isTailnet()) return "through Tailscale: each song downloads completely, then plays";
  if (hlsWanted()) return `YouTube songs as HLS (Safari)${dual ? ", preloading the next song" : ""}`;
  const why = [!nativeHls && "no built-in HLS", opusOk && "plays Opus"].filter(Boolean).join(", ");
  return `plain streams${why ? ` (${why})` : ""}${dual ? ", preloading the next song" : ""}`;
}

/** Ask the server where a song plays from (remembered for `playUrl`). Null: it couldn't say. */
function sourceFirst(id: string): Promise<SourceInfo | null> {
  return api.source(id).then(
    (s) => {
      knownSource.set(id, s.source);
      knownLoudness.set(id, s.loudnessDb ?? null);
      if (activeVideoId === id) setTrackLoudnessDb(s.loudnessDb ?? null);
      return s;
    },
    () => null,
  );
}

/** The server URL to play a track from: the plain stream, or in Safari a YouTube song's HLS playlist. */
function playUrl(track: Track): string {
  const id = track.videoId;
  const hls = hlsWanted() && knownSource.get(id) === "youtube" && !hlsFailed.has(id);
  return hls ? hlsUrl(id) : streamUrl(id);
}

function publishBuffered() {
  const b = audio.buffered;
  const out: [number, number][] = [];
  for (let i = 0; i < b.length; i++) out.push([Math.floor(b.start(i) * 2) / 2, Math.ceil(b.end(i) * 2) / 2]);
  const prev = get().buffered;
  if (prev.length === out.length && prev.every((r, i) => r[0] === out[i][0] && r[1] === out[i][1])) return;
  set({ buffered: out });
}

// ---- stalls ---------------------------------------------------------------------------------

/** Waiting right after a load or seek is normal; only count stalls after this time. */
let quietUntil = 0;
let lastQualityReload = -Infinity;
const quiet = () => (quietUntil = performance.now() + 4000);

// Watchdog: a song that should be playing but hasn't moved has stalled: for 2 s mid-song, or for
// 5 s at the start once audio has begun arriving (browsers like Firefox hold a song at 0:00 until
// they've buffered enough to play it through; waiting on the server's own lookup isn't counted).
// Polling rather than the "waiting" event, which browsers fire inconsistently.
let watchTime = -1;
let watchSince = 0;
setInterval(() => {
  const now = performance.now();
  if (audio.paused || audio.ended || !audio.src || isSilent() || isTailnet()) {
    watchTime = -1;
    return;
  }
  if (audio.currentTime !== watchTime) {
    watchTime = audio.currentTime;
    watchSince = now;
    return;
  }
  if (now < quietUntil) return;
  const started = audio.currentTime >= 1;
  let since = watchSince;
  if (!started) {
    const arrived = info.get(audio)?.meter?.start; // set when audio began arriving
    if (arrived == null) return;
    since = Math.max(since, arrived);
  }
  if (now - since > (started ? 2000 : 5000)) {
    watchSince = now; // count each stall once
    onStall();
  }
}, 500);

function onStall() {
  if (audio.paused || isTailnet()) return;
  const lower = reportStall(info.get(audio)?.kbps ?? null);
  // Without Opus, YouTube has only the one AAC file that plays right: a reload gets the same.
  if (!opusOk && get().source === "youtube") return;
  if (!lower || performance.now() - lastQualityReload < 20000) return;
  if (!switchQuality()) return; // the next song gets the lower quality
  lastQualityReload = performance.now();
  get().toastMsg("Slow connection to the server: switching to lower quality");
}

// ---- switching quality mid-song -------------------------------------------------------------

/** A lower-quality copy of the playing song, loading in the spare element (see `switchQuality`). */
type Swap = { el: HTMLAudioElement; ac: AbortController; timer: ReturnType<typeof setTimeout>; source?: AudioSource };
let swap: Swap | null = null;
/** `loadToken` of the song whose switch failed (its new stream couldn't seek): not tried again. */
let swapFailedFor = -1;

function seekableAt(el: HTMLAudioElement, t: number) {
  const s = el.seekable;
  for (let i = 0; i < s.length; i++) if (s.start(i) <= t && t <= s.end(i)) return true;
  return false;
}

/**
 * Move the playing song to the (now lower) quality budget without losing its place. The new
 * stream loads in the spare element, is moved to the same spot, and replaces the playing one only
 * once it's ready to play there. A stream that can't seek (a Plex or Jellyfin transcode, yt-dlp's
 * pipe) is dropped, and the song carries on as it was. With a single element (iOS) reloading would
 * start the song over unless it has only just begun, so there the next song gets the new budget.
 * False: nothing was started.
 */
function switchQuality(): boolean {
  const it = current();
  if (!it || it.track.videoId !== activeVideoId || isSilent() || swapFailedFor === loadToken) return false;
  if (!dual) {
    if (audio.currentTime > 10) return false;
    reloadAtPosition();
    return true;
  }
  if (fade) return false;
  cancelSwap();
  const old = audio;
  const el = spareEl();
  if (spare?.el === el) spare = null; // the next song preloads again afterwards
  const videoId = it.track.videoId;
  const token = loadToken;
  const local = localUrl(videoId);
  const url = local ?? playUrl(it.track);
  const ac = new AbortController();
  const s: Swap = {
    el,
    ac,
    timer: setTimeout(() => swap === s && failSwap(token), 30000),
    source: local ? "local" : undefined,
  };
  swap = s;
  let seeks = 0;
  /** Where the new stream should be: where the playing one is now (it may have moved on). */
  const align = () => {
    const target = old.currentTime;
    if (Math.abs(el.currentTime - target) <= 2) return true;
    if (++seeks > 3 || !seekableAt(el, target)) failSwap(token);
    else el.currentTime = target;
    return false;
  };
  const check = () => {
    if (swap !== s) return;
    if (token !== loadToken || audio !== old) return cancelSwap();
    if (el.seeking || el.readyState < 3 || !align()) return;
    swap = null;
    clearTimeout(s.timer);
    ac.abort();
    // The same play carries on: no second "start" report for it.
    const reported = lastReportAt;
    activate(el, videoId, !old.paused, 0);
    lastReportAt = reported;
    if (s.source) set({ source: s.source });
  };
  const opts = { signal: ac.signal };
  el.addEventListener("loadedmetadata", () => swap === s && align(), opts);
  el.addEventListener("canplay", check, opts);
  el.addEventListener("seeked", check, opts);
  el.addEventListener("error", () => swap === s && failSwap(token), opts);
  el.src = url;
  assign(el, videoId, url);
  if (!local) {
    api
      .source(videoId)
      .then((r) => {
        knownSource.set(videoId, r.source);
        knownLoudness.set(videoId, r.loudnessDb ?? null);
        setKbps(el, videoId, r.kbps ?? typicalKbps(r.source));
        if (swap === s) s.source = r.source;
      })
      .catch(() => {});
  }
  return true;
}

/** The switch can't work for this song: keep playing the stream it has. */
function failSwap(token: number) {
  swapFailedFor = token;
  cancelSwap();
}

/** Drop a quality switch being prepared, freeing the spare element. */
function cancelSwap() {
  const s = swap;
  if (!s) return;
  swap = null;
  clearTimeout(s.timer);
  s.ac.abort();
  if (s.el !== audio) resetEl(s.el);
}

/** Reload the current song at the current quality budget, carrying on from the same spot. */
function reloadAtPosition(play = true) {
  const it = current();
  if (!it || it.track.videoId !== activeVideoId) return;
  const el = audio;
  const at = el.currentTime;
  const local = localUrl(it.track.videoId);
  const url = local ?? playUrl(it.track);
  el.src = url;
  assign(el, it.track.videoId, url);
  if (local) set({ source: "local", streamKbps: null });
  else fetchSource(el, it.track.videoId, loadToken);
  quiet();
  el.addEventListener("loadedmetadata", () => audio === el && (el.currentTime = at), { once: true });
  if (play) el.play().catch(() => {});
}

/**
 * The server now plays `videoId` from a different source (a Plex version was picked, or Plex
 * turned off for it): forget copies loaded in advance, and if it's the song playing, switch it
 * over at the same spot, keeping it playing or paused.
 */
export function reloadSource(videoId: string) {
  bumpSourceRev(videoId);
  invalidateLocal(videoId);
  cancelSwap();
  for (const [k, v] of blobs) {
    if (!k.startsWith(`${videoId}|`) && !k.startsWith(`${videoId}pipe|`)) continue;
    if (!els.some((el) => el.src === v.url)) URL.revokeObjectURL(v.url);
    blobs.delete(k);
  }
  if (spare?.videoId === videoId) {
    resetEl(spare.el);
    spare = null;
  }
  const it = current();
  if (!it || it.track.videoId !== videoId || activeVideoId !== videoId) return;
  const play = !audio.paused;
  // The music folder on this device may have it now (or not any more): decide again first.
  if (needsDecision(videoId)) {
    void prepareLocal(it.track).then(() => switchSource(videoId, play));
    return;
  }
  switchSource(videoId, play);
}

/** Load `videoId` (the song playing) again from wherever it plays from now, at the same spot. */
function switchSource(videoId: string, play: boolean) {
  const it = current();
  if (!it || it.track.videoId !== videoId || activeVideoId !== videoId) return;
  if (!isTailnet() || localUrl(videoId)) return reloadAtPosition(play);
  const el = audio;
  const at = el.currentTime;
  const old = el.src;
  const token = loadToken;
  loadBlob(videoId)
    .then((l) => {
      if (token !== loadToken || audio !== el) return;
      el.src = l.url;
      assign(el, videoId, l.url, l.kbps);
      set({ source: l.source, streamKbps: l.kbps });
      quiet();
      el.addEventListener("loadedmetadata", () => audio === el && (el.currentTime = at), { once: true });
      if (play) el.play().catch(() => {});
      if (old.startsWith("blob:")) URL.revokeObjectURL(old);
    })
    .catch((e) => get().toastMsg(`Couldn't switch versions: ${(e as Error).message}`));
}

const set = useStore.setState;
const get = useStore.getState;

function current(): QueueItem | undefined {
  const q = get().queue;
  return q ? q.items[q.index] : undefined;
}

// ---- iOS autoplay unlock ---------------------------------------------------------------
// Playing anything from inside a tap "unlocks" the element so later async play() calls work.

let silentUrl: string | null = null;
let unlocked = false;
function silent() {
  if (!silentUrl) {
    const n = 800;
    const b = new ArrayBuffer(44 + n * 2);
    const v = new DataView(b);
    const w = (o: number, s: string) => [...s].forEach((c, i) => v.setUint8(o + i, c.charCodeAt(0)));
    w(0, "RIFF"); v.setUint32(4, 36 + n * 2, true); w(8, "WAVE"); w(12, "fmt ");
    v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true);
    v.setUint32(24, 8000, true); v.setUint32(28, 16000, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true);
    w(36, "data"); v.setUint32(40, n * 2, true);
    silentUrl = URL.createObjectURL(new Blob([b], { type: "audio/wav" }));
  }
  return silentUrl;
}
const isSilentEl = (el: HTMLAudioElement) => !!silentUrl && el.src === silentUrl;
const isSilent = () => isSilentEl(audio);
function unlockAudio() {
  if (unlocked) return;
  unlocked = true;
  audio.src = silent();
  audio.play().catch(() => {});
}

// ---- tailnet audio blobs -----------------------------------------------------------------

type Loaded = { url: string; source: AudioSource | null; kbps: number | null };
const blobs = new Map<string, Loaded>();
const inflight = new Map<string, Promise<Loaded>>();

function loadBlob(videoId: string, via?: "pipe"): Promise<Loaded> {
  const key = `${videoId}${via ?? ""}|${qualityBudget() ?? "max"}`;
  const hit = blobs.get(key);
  if (hit) {
    blobs.delete(key); // refresh LRU position
    blobs.set(key, hit);
    return Promise.resolve(hit);
  }
  const running = inflight.get(key);
  if (running) return running;
  const p = fetchAudio(videoId, via, undefined, !opusOk)
    .then(async (r) => {
      if (!r.ok) throw new Error(`stream failed (${r.status})`);
      const source = (r.headers.get("x-audio-source") as Loaded["source"]) ?? null;
      const type = r.headers.get("content-type") ?? "audio/mp4";
      const kbps = Number(r.headers.get("x-audio-kbps")) || null;
      // Timed from the response headers, so the server's own lookup isn't counted.
      const t0 = performance.now();
      const data = await r.arrayBuffer();
      const secs = (performance.now() - t0) / 1000;
      if (data.byteLength > 300_000 && secs > 0.2) reportSpeed((data.byteLength * 8) / 1000 / secs);
      const blob = new Blob([data], { type });
      const loaded = { url: URL.createObjectURL(blob), source, kbps };
      blobs.set(key, loaded);
      // Keep a few tracks around; never revoke the one that's playing.
      for (const [k, v] of blobs) {
        if (blobs.size <= 4) break;
        if (!els.some((el) => el.src === v.url)) {
          URL.revokeObjectURL(v.url);
          blobs.delete(k);
        }
      }
      return loaded;
    })
    .finally(() => inflight.delete(key));
  inflight.set(key, p);
  return p;
}

// ---- one device plays at a time -------------------------------------------------------------
// Every device follows the shared queue, and each moves it on when its own copy of a song ends
// (or fails). Two devices playing at once would play over each other and cut each other's songs
// short, so a device that starts playing claims the player and the others pause.

/** This page, among the devices playing the queue. */
const deviceId = randomId();
/** The device that last claimed the player, as far as this page knows. */
let playerDevice: string | null = null;
/**
 * This device's latest claim: `state` of the request, and whether its event has come back on the
 * event stream (the server sends claims in the order it took them, so any claim seen before ours
 * came back is older than ours).
 */
let claim: { state: "sent" | "ok" | "failed"; echoed: boolean } | null = null;

function claimPlayer() {
  if (isOfflineMode()) return;
  if (playerDevice === deviceId) return;
  playerDevice = deviceId;
  const c: NonNullable<typeof claim> = { state: "sent", echoed: false };
  claim = c;
  const send = (retry: boolean) =>
    api.claimPlayer(deviceId).then(
      () => (c.state = "ok"),
      () => {
        if (claim !== c) return;
        if (retry) setTimeout(() => claim === c && send(false), 2000);
        else c.state = "failed";
      },
    );
  void send(true);
}

/** A claim on the event stream. */
function playerEvent(id: string) {
  if (id === deviceId) {
    if (claim) claim.echoed = true;
    return;
  }
  // Ours is on its way and the server hasn't sent it back yet: this claim came before it.
  if (playerDevice === deviceId && claim && !claim.echoed && claim.state !== "failed") return;
  otherDevicePlaying(id);
}

/** Another device started playing: stop here. */
function otherDevicePlaying(id: string) {
  playerDevice = id;
  claim = null;
  if (audio.paused && !get().playing) return;
  const it = current();
  if (pending && it) {
    // A song is on its way and would start once it arrives: load it paused instead.
    setSrc(it.track, false);
    set({ buffering: false });
  }
  pause();
  get().toastMsg("Playing on another device");
}

// ---- reporting -------------------------------------------------------------------------

function report(event: "start" | "progress" | "end") {
  if (isOfflineMode()) return;
  if (!sessionTrack || !sessionId) return;
  lastReportAt = Date.now();
  // The server's answer says who has the player; it only counts against this device's claim if
  // the claim was settled before this report was sent (else the server may not have it yet).
  const sentClaim = claim;
  const settled = !!sentClaim && sentClaim.state !== "sent";
  api
    .playback({
      sessionId,
      track: sessionTrack,
      event,
      position: audio.currentTime || 0,
      duration: isFinite(audio.duration) ? audio.duration : undefined,
      source: get().source,
    })
    .then((r) => {
      // The event stream may have missed another device's claim (iOS drops it in the background).
      if (!r.player || r.player === deviceId || audio.paused) return;
      if (playerDevice === deviceId && !(claim === sentClaim && settled)) return;
      otherDevicePlaying(r.player);
    })
    .catch(() => {});
}

function beginSession(track: Track) {
  if (sessionTrack) report("end");
  sessionId = randomId();
  sessionTrack = track;
  lastReportAt = 0;
}

// ---- loading ---------------------------------------------------------------------------

function setSrc(track: Track, autoplay: boolean, fadeSeconds = 0, startAt?: number) {
  recoveries = 0;
  // A quality switch being prepared in the spare element: that element is about to be reused.
  cancelSwap();
  const token = ++loadToken;
  pending = true;
  pendingSeek =
    startAt != null && isFinite(startAt) && startAt > 0.5
      ? { videoId: track.videoId, time: startAt, retries: 0 }
      : null;
  setTrackLoudnessDb(knownLoudness.get(track.videoId) ?? null);
  // `playing`: what it will do once loaded, so the button shows that (with the loading ring).
  set({
    source: null,
    position: pendingSeek ? pendingSeek.time : 0,
    duration: track.duration ?? 0,
    buffering: true,
    buffered: [],
    streamKbps: null,
    playing: autoplay,
  });
  updateMediaSession(track);
  scheduleWarmNext();
  quiet();
  // Prefer a locally downloaded offline copy before hitting the server.
  if (isDownloaded(track.videoId)) {
    const el = spareEl();
    if (
      dual &&
      spare &&
      spare.el === el &&
      spare.videoId === track.videoId &&
      spare.key === `offline:${track.videoId}` &&
      spare.ready &&
      !el.error
    ) {
      spare = null;
      if (!fadeSeconds) endFade();
      set({ source: "cache", streamKbps: null });
      activate(el, track.videoId, autoplay, fadeSeconds);
      return;
    }
    if (autoplay && !unlocked) unlockAudio();
    void getOfflineBlobUrl(track.videoId).then((blobUrl) => {
      if (token !== loadToken) return;
      if (blobUrl) {
        loadOfflineBlob(track, blobUrl, autoplay, fadeSeconds);
        return;
      }
      continueSetSrc(track, autoplay, fadeSeconds, token);
    });
    return;
  }
  continueSetSrc(track, autoplay, fadeSeconds, token);
}

function loadOfflineBlob(track: Track, blobUrl: string, autoplay: boolean, fadeSeconds: number) {
  if (dual) {
    if (!fadeSeconds) endFade();
    const el = spareEl();
    if (spare?.el === el) spare = null;
    el.src = blobUrl;
    assign(el, track.videoId, blobUrl);
    set({ source: "cache", streamKbps: null });
    activate(el, track.videoId, autoplay, fadeSeconds);
    return;
  }
  audio.src = blobUrl;
  assign(audio, track.videoId, blobUrl);
  activeVideoId = track.videoId;
  loaded();
  set({ source: "cache", streamKbps: null });
  const rate = getAudioEffectsState().playbackSpeed;
  if (Math.abs(audio.playbackRate - rate) > 0.001) audio.playbackRate = rate;
  if (autoplay) audio.play().catch(() => {});
  else set({ buffering: false });
}

function continueSetSrc(track: Track, autoplay: boolean, fadeSeconds: number, token: number) {
  // Whether it plays from the music folder on this device is decided first (only when one is set
  // up and on; the server is asked about the sources ahead of it).
  if (!isOfflineMode() && needsDecision(track.videoId)) {
    void prepareLocal(track).then(() => token === loadToken && loadSrc(track, autoplay, fadeSeconds, token));
    return;
  }
  loadSrc(track, autoplay, fadeSeconds, token);
}

function loadSrc(track: Track, autoplay: boolean, fadeSeconds: number, token: number) {
  const local = localUrl(track.videoId);
  if (!local && isOfflineMode()) {
    endFade();
    audio.pause();
    loaded();
    set({ buffering: false, playing: false });
    get().toastMsg("Offline mode: song not downloaded");
    return;
  }
  if (dual) return setSrcDual(track, autoplay, fadeSeconds, token);

  if (!local && hlsWanted()) return loadAfterSource(track, autoplay, token);
  if (local || !isTailnet()) {
    const url = local ?? playUrl(track);
    audio.src = url;
    assign(audio, track.videoId, url);
    activeVideoId = track.videoId;
    loaded();
    const rate = getAudioEffectsState().playbackSpeed;
    if (Math.abs(audio.playbackRate - rate) > 0.001) audio.playbackRate = rate;
    if (autoplay) audio.play().catch(() => {});
    if (local) set({ source: "local", streamKbps: null });
    else fetchSource(audio, track.videoId, token);
    return;
  }

  // The previous song stops while this one downloads.
  audio.pause();
  loadBlob(track.videoId)
    .then((l) => {
      if (token !== loadToken) return;
      lastReportAt = 0;
      audio.src = l.url;
      assign(audio, track.videoId, l.url, l.kbps);
      activeVideoId = track.videoId;
      loaded();
      set({ source: l.source, streamKbps: l.kbps });
      const rate = getAudioEffectsState().playbackSpeed;
      if (Math.abs(audio.playbackRate - rate) > 0.001) audio.playbackRate = rate;
      if (autoplay) audio.play().catch(() => {});
      else set({ buffering: false });
    })
    .catch((e) => {
      if (token !== loadToken) return;
      loaded();
      get().toastMsg(`Couldn't load “${track.title}”: ${(e as Error).message}`);
      set({ buffering: false, playing: false });
    });
}

/** Safari: ask where the song plays from, then load the matching URL (see `playUrl`). */
function loadAfterSource(track: Track, autoplay: boolean, token: number) {
  const id = track.videoId;
  audio.pause();
  void sourceFirst(id).then((s) => {
      if (token !== loadToken) return;
      const url = playUrl(track);
      audio.src = url;
      assign(audio, id, url);
      activeVideoId = id;
      loaded();
      if (s) {
        setKbps(audio, id, s.kbps ?? typicalKbps(s.source));
        setTrackLoudnessDb(s.loudnessDb ?? null);
        set({ source: s.source });
      }
      const rate = getAudioEffectsState().playbackSpeed;
      if (Math.abs(audio.playbackRate - rate) > 0.001) audio.playbackRate = rate;
      if (autoplay) audio.play().catch(() => {});
    });
}

/** Two-element version: use the preloaded spare when it holds this track, else load into it. */
function setSrcDual(track: Track, autoplay: boolean, fadeSeconds: number, token: number) {
  // A crossfade still running (e.g. skipping again mid-fade): finish it so its element is free.
  if (!fadeSeconds) endFade();
  const el = spareEl();
  // In Safari a spare loaded before its source was known may hold the plain stream of a YouTube song.
  const pre =
    spare && spare.el === el && spare.videoId === track.videoId && spare.ready && !el.error && (localUrl(track.videoId) || spare.key === playUrl(track))
      ? spare
      : null;
  spare = null;
  if (pre) {
    if (pre.source !== undefined) set({ source: pre.source });
    else fetchSource(el, track.videoId, token);
    activate(el, track.videoId, autoplay, fadeSeconds);
    return;
  }
  const local = localUrl(track.videoId);
  if (!local && hlsWanted()) {
    if (!fadeSeconds) audio.pause();
    void sourceFirst(track.videoId).then((s) => {
      if (token !== loadToken) return;
      const url = playUrl(track);
      el.src = url;
      assign(el, track.videoId, url);
      if (s) {
        setKbps(el, track.videoId, s.kbps ?? typicalKbps(s.source));
        set({ source: s.source });
      }
      activate(el, track.videoId, autoplay, fadeSeconds);
    });
    return;
  }
  if (local || !isTailnet()) {
    const url = local ?? playUrl(track);
    el.src = url;
    assign(el, track.videoId, url);
    if (local) set({ source: "local" });
    else fetchSource(el, track.videoId, token);
    activate(el, track.videoId, autoplay, fadeSeconds);
    return;
  }
  // The old song shouldn't keep playing while the new one downloads (unless we're fading).
  if (!fadeSeconds) audio.pause();
  loadBlob(track.videoId)
    .then((l) => {
      if (token !== loadToken) return;
      el.src = l.url;
      assign(el, track.videoId, l.url, l.kbps);
      set({ source: l.source });
      activate(el, track.videoId, autoplay, fadeSeconds);
    })
    .catch((e) => {
      if (token !== loadToken) return;
      loaded();
      get().toastMsg(`Couldn't load “${track.title}”: ${(e as Error).message}`);
      set({ buffering: false, playing: false });
    });
}

function fetchSource(el: HTMLAudioElement, videoId: string, token: number) {
  api
    .source(videoId)
    .then((s) => {
      knownSource.set(videoId, s.source);
      knownLoudness.set(videoId, s.loudnessDb ?? null);
      setKbps(el, videoId, s.kbps ?? typicalKbps(s.source));
      if (token === loadToken) {
        setTrackLoudnessDb(s.loudnessDb ?? null);
        set({ source: s.source });
      }
    })
    .catch(() => {});
}

/** Make `el` the playing element; the previous one stops, or fades out over `fadeSeconds`. */
function activate(el: HTMLAudioElement, videoId: string, autoplay: boolean, fadeSeconds: number) {
  const old = audio;
  audio = el;
  loaded();
  activeVideoId = videoId;
  lastReportAt = 0;
  quiet();
  setTrackLoudnessDb(knownLoudness.get(videoId) ?? null);
  const rate = getAudioEffectsState().playbackSpeed;
  if (Math.abs(el.playbackRate - rate) > 0.001) el.playbackRate = rate;
  set({ streamKbps: info.get(el)?.kbps ?? null });
  publishBuffered();
  if (fadeSeconds > 0 && old !== el && !old.paused && !isSilentEl(old)) {
    el.volume = 0;
    startFade(old, el, fadeSeconds);
  } else {
    el.volume = effectiveVolume();
    if (old !== el) {
      old.pause();
      resetEl(old);
    }
  }
  if (autoplay) el.play().catch(() => {});
  else set({ playing: false, buffering: false });
  if (el.readyState >= 1) tryApplyPendingSeek(el);
  if (el.readyState >= 3) set({ buffering: false });
  if (isFinite(el.duration)) set({ duration: el.duration });
}

function resetEl(el: HTMLAudioElement) {
  if (!el.getAttribute("src")) return;
  el.removeAttribute("src");
  el.load();
}

// ---- preloading the next song --------------------------------------------------------------

/** The current song is fully downloaded (or nearly over, if the browser stopped buffering ahead). */
function currentLoaded() {
  if (isTailnet()) return true; // a blob is complete by the time it plays
  const d = audio.duration;
  if (!isFinite(d) || d <= 0) return false;
  const b = audio.buffered;
  if (b.length && b.end(b.length - 1) >= d - 1) return true;
  return d - audio.currentTime < 30 + crossfade;
}

function maybePreload() {
  // `swap`: the spare element is busy with the playing song at a lower quality.
  if (!dual || fade || swap) return;
  const q = get().queue;
  if (q?.repeatMode === "one") return;
  const cur = current();
  const n = q?.items[q.index + 1] ?? (q?.repeatMode === "all" && q.items.length > 1 ? q.items[0] : undefined);
  if (!cur || cur.uid !== loadedUid || cur.track.videoId !== activeVideoId || !audio.src || isSilent()) return;
  if (!n) return;
  const videoId = n.track.videoId;
  const el = spareEl();
  if (isDownloaded(videoId)) {
    const key = `offline:${videoId}`;
    if (spare && spare.el === el && spare.videoId === videoId && spare.key === key) return;
    if (!currentLoaded()) return;
    const entry: NonNullable<typeof spare> = { el, videoId, key, ready: false };
    spare = entry;
    void getOfflineBlobUrl(videoId).then((blobUrl) => {
      if (spare !== entry || el === audio) return;
      if (!blobUrl) {
        spare = null;
        return;
      }
      el.src = blobUrl;
      assign(el, videoId, blobUrl);
      el.load();
      entry.source = "cache";
      entry.ready = true;
    });
    return;
  }
  if (!isOfflineMode() && needsDecision(videoId)) {
    // Decide (music folder or server) once the current song has loaded, then preload.
    if (currentLoaded()) void prepareLocal(n.track).then(() => maybePreload());
    return;
  }
  const local = localUrl(videoId);
  if (!local && isOfflineMode()) return;
  const key = local ?? playUrl(n.track); // includes the quality budget
  if (spare && spare.el === el && spare.videoId === videoId) {
    // Already preloaded. Redo it only if the quality budget changed and it isn't fully loaded yet.
    const full = isFinite(el.duration) && loadedFromStart(el) >= el.duration - 1;
    if (spare.key === key || !spare.ready || full) return;
  }
  if (!currentLoaded()) return;
  if (!local && hlsWanted() && !knownSource.has(videoId)) {
    // Safari: the URL depends on the source (see playUrl); preload once it's known.
    void sourceFirst(videoId).then((s) => s && maybePreload());
    return;
  }
  const entry: NonNullable<typeof spare> = { el, videoId, key, ready: false };
  spare = entry;
  if (local) {
    el.src = local;
    assign(el, videoId, local);
    el.load();
    entry.ready = true;
    entry.source = "local";
    return;
  }
  if (!isTailnet()) {
    el.src = key;
    assign(el, videoId, key);
    el.load();
    entry.ready = true;
    api
      .source(videoId)
      .then((s) => {
        knownSource.set(videoId, s.source);
        knownLoudness.set(videoId, s.loudnessDb ?? null);
        entry.source = s.source;
        setKbps(el, videoId, s.kbps ?? typicalKbps(s.source));
      })
      .catch(() => {});
    return;
  }
  loadBlob(videoId)
    .then((l) => {
      if (spare !== entry || el === audio) return;
      el.src = l.url;
      assign(el, videoId, l.url, l.kbps);
      el.load();
      entry.source = l.source;
      entry.ready = true;
    })
    .catch(() => spare === entry && (spare = null));
}

// ---- crossfade ----------------------------------------------------------------------------

let fade: { old: HTMLAudioElement; neu: HTMLAudioElement; timer: ReturnType<typeof setInterval> } | null = null;

function startFade(old: HTMLAudioElement, neu: HTMLAudioElement, seconds: number) {
  endFade();
  const ms = seconds * 1000;
  // The clock starts once the new song is actually playing, so a slow start doesn't cut the old one short.
  let start: number | null = null;
  const step = () => {
    if (start === null) {
      if (neu.paused || neu.currentTime <= 0) return;
      start = performance.now();
    }
    const t = Math.min(1, (performance.now() - start) / ms);
    const base = effectiveVolume();
    // Equal-power curve: the overall loudness stays even through the fade.
    neu.volume = base * Math.sin((t * Math.PI) / 2);
    old.volume = base * Math.cos((t * Math.PI) / 2);
    if (t >= 1 || old.ended) endFade();
  };
  fade = { old, neu, timer: setInterval(step, 50) };
}

function endFade() {
  if (!fade) return;
  const { old, neu, timer } = fade;
  fade = null;
  clearInterval(timer);
  neu.volume = effectiveVolume();
  old.pause();
  old.volume = effectiveVolume();
  resetEl(old);
  maybePreload();
}

/** Start the next song early and fade across, `crossfade` seconds before the end. */
function checkCrossfade() {
  if (!dual || crossfade <= 0 || fade || audio.paused || isSilent()) return;
  if (getSleepTimerSnapshot().mode === "endOfTrack") return;
  const d = audio.duration;
  if (!isFinite(d) || d < crossfade * 2 + 5) return; // short tracks just play out
  const remaining = d - audio.currentTime;
  if (remaining > crossfade || remaining <= 0.2) return;
  const q = get().queue;
  const cur = current();
  if (!q || !cur || cur.track.videoId !== activeVideoId) return;
  if (q.repeatMode === "one") return;
  const hasNext = !!q.items[q.index + 1] || (q.repeatMode === "all" && q.items.length > 1);
  if (!hasNext) return;
  next(true, remaining);
}

/** Call inside a click handler so mobile browsers allow playback to start. `auto`: not the user's doing. */
function prime(track: Track, fadeSeconds = 0, auto = false, startAt?: number) {
  if (!auto) failedInARow = 0;
  pendingVideoId = track.videoId;
  resumeAudioContext();
  if (isTailnet() || isDownloaded(track.videoId)) unlockAudio();
  beginSession(track);
  setSrc(track, true, fadeSeconds, startAt);
}

let followedProfile: string | undefined;

function follow(q: Queue | null) {
  // Switching listener profile swaps the whole queue: stop rather than jump into the other profile's track.
  const profileChanged = !!q && followedProfile !== undefined && q.profile !== followedProfile;
  if (q) followedProfile = q.profile;
  if (profileChanged) audio.pause();
  const item = q ? q.items[q.index] : undefined;
  if (!item) {
    if (loadedUid) {
      endFade();
      cancelSwap();
      audio.pause();
      audio.removeAttribute("src");
      audio.load();
      if (spare) resetEl(spare.el);
      spare = null;
      activeVideoId = null;
      loadedUid = null;
      if (sessionTrack) report("end");
      sessionTrack = null;
      set({ playing: false, position: 0, duration: 0, source: null, buffered: [], streamKbps: null });
    }
    return;
  }
  if (item.uid === loadedUid) return;
  if (pendingVideoId && item.track.videoId === pendingVideoId) {
    // Already loading it from the user gesture.
    pendingVideoId = null;
    loadedUid = item.uid;
    return;
  }
  const wasPlaying = !audio.paused && !profileChanged;
  loadedUid = item.uid;
  beginSession(item.track);
  setSrc(item.track, wasPlaying);
}

useStore.subscribe((s, prev) => {
  if (s.queue !== prev.queue) {
    follow(s.queue);
    // The next song may have changed (queue edited, shuffled, added to).
    maybePreload();
  }
});

/** Get the next track ready ahead of time so transitions are near-gapless. */
function scheduleWarmNext() {
  clearTimeout(warmTimer);
  if (dual) return; // the spare element preloads instead (maybePreload)
  warmTimer = setTimeout(
    () => {
      const q = get().queue;
      if (q?.repeatMode === "one") return;
      const next = q?.items[q.index + 1];
      if (!next) return;
      if (isDownloaded(next.track.videoId)) return;
      if (isOfflineMode()) return;
      if (needsDecision(next.track.videoId)) void prepareLocal(next.track);
      if (localUrl(next.track.videoId)) return;
      if (isTailnet()) {
        loadBlob(next.track.videoId).catch(() => {});
      } else {
        // Makes the server resolve the stream URL with yt-dlp now rather than at transition time.
        fetch(streamUrl(next.track.videoId), { headers: { Range: "bytes=0-1" } })
          .then((r) => r.body?.cancel())
          .catch(() => {});
      }
    },
    isTailnet() ? 3000 : 8000,
  );
}

// ---- audio events ------------------------------------------------------------------------
// Both elements get the listeners; only the active one drives the UI and the queue. The spare's
// (preloading) and a fading-out element's events are ignored, except a failed preload.

/**
 * A new song is on its way (looking up its source, or downloading it through the tailnet) and the
 * element still holds the previous one: its events (time, length, pause, ending) aren't the new
 * song's, so they're ignored until the new song is in place (`loaded`).
 */
let pending = false;
/** The new song is in the playing element: its events count again. */
function loaded() {
  pending = false;
}

function on(type: string, fn: (el: HTMLAudioElement) => void) {
  for (const el of els) {
    el.addEventListener(type, () => {
      if (el === audio && !isSilentEl(el) && !pending) fn(el);
    });
  }
}

for (const el of els) {
  // Speed measurement runs on both elements (the spare's preload counts too).
  el.addEventListener("loadedmetadata", () => startMeter(el));
  el.addEventListener("progress", () => measure(el, false));
  el.addEventListener("suspend", () => measure(el, true));
  el.addEventListener("seeking", () => {
    const m = info.get(el)?.meter;
    if (m) m.done = true;
  });
  el.addEventListener("error", () => {
    if (spare && spare.el === el && el !== audio) {
      spare = null; // load it normally when its turn comes
    }
  });
  // Only the playing element (and one fading out) may make sound. iOS can start the spare by
  // itself (resuming what an interruption stopped, when it holds the next song by then): that
  // played over the current song, and pausing didn't reach it.
  el.addEventListener("play", () => {
    if (el !== audio && fade?.old !== el) el.pause();
  });
}

on("playing", () => {
  set({ playing: true, buffering: false });
  claimPlayer();
  if (lastReportAt === 0) report("start");
});
on("pause", () => {
  set({ playing: false });
  saveResumePos(true);
});
on("waiting", () => set({ buffering: true }));
on("loadedmetadata", (el) => {
  tryApplyPendingSeek(el);
});
on("canplay", (el) => {
  set({ buffering: false });
  tryApplyPendingSeek(el);
});
on("seeked", () => set({ position: shownTime() }));
on("durationchange", () => {
  if (isFinite(audio.duration)) set({ duration: audio.duration });
  publishBuffered();
});
on("progress", () => {
  publishBuffered();
  maybePreload();
});
on("timeupdate", () => {
  set({ position: shownTime() });
  if (audio.currentTime >= 30) failedInARow = 0;
  publishBuffered();
  if (!audio.paused) {
    saveResumePos(false);
    if (Date.now() - lastReportAt > 15000) report("progress");
  }
  maybePreload();
  checkCrossfade();
  if ("mediaSession" in navigator && isFinite(audio.duration) && audio.duration > 0) {
    try {
      navigator.mediaSession.setPositionState({
        duration: audio.duration,
        position: Math.min(audio.currentTime, audio.duration),
        playbackRate: audio.playbackRate,
      });
    } catch {
      /* ignore */
    }
  }
});
on("ended", () => {
  failedInARow = 0;
  report("end");
  sessionTrack = null;
  clearSavedResumePos();
  if (onTrackEndedForSleepTimer()) {
    return;
  }
  const q = get().queue;
  const cur = current();
  if (q?.repeatMode === "one" && cur) {
    beginSession(cur.track);
    seek(0);
    audio.play().catch(() => {});
    return;
  }
  next(true);
});
on("error", () => {
  const it = current();
  if (!it || !audio.src) return;
  // Only a song that was playing (or about to) may be started again. A device sitting paused on
  // the shared queue, whose copy of the song failed to load in the background, must stay quiet
  // and must not skip the queue for every device: play() loads it again when asked.
  const wantsPlay = !audio.paused || get().playing;
  if (!wantsPlay) {
    set({ buffering: false });
    return;
  }
  const local = localUrl(it.track.videoId);
  if (local && audio.src === local) {
    // The file in the music folder couldn't be played (moved, unreadable): the server plays it.
    skipLocal(it.track.videoId);
    setSrc(it.track, true);
    return;
  }
  if (audio.src.includes("/hls")) {
    // The HLS playlist didn't play: the plain stream, from the same spot.
    hlsFailed.add(it.track.videoId);
    const at = audio.currentTime;
    const url = streamUrl(it.track.videoId);
    audio.src = url;
    assign(audio, it.track.videoId, url);
    if (at > 0) audio.addEventListener("loadedmetadata", () => (audio.currentTime = at), { once: true });
    audio.play().catch(() => {});
    return;
  }
  if (recoveries < 2) {
    const step = recoveries++;
    const token = loadToken;
    if (isTailnet()) {
      // Retry through yt-dlp's pipe mode (the download was whole, so there's no spot to keep).
      recoveries = 2;
      loadBlob(it.track.videoId, "pipe")
        .then((l) => {
          if (token !== loadToken) return;
          audio.src = l.url;
          assign(audio, it.track.videoId, l.url, l.kbps);
          audio.play().catch(() => {});
        })
        .catch(() => next(true));
    } else {
      // The page's address may have stopped reaching the server (e.g. left home Wi-Fi):
      // re-check, and reload this track over the Tailscale fallback if that's now in use.
      const el = audio;
      const at = el.currentTime;
      detectConnection(true).then((c) => {
        if (token !== loadToken || audio !== el) return;
        if (c?.mode === "tailnet") {
          setSrc(it.track, true);
          return;
        }
        // First the same stream again, from the same spot: a dropped connection or an expired
        // YouTube link (the server looks the song up afresh) carries on where it stopped. Then
        // yt-dlp's pipe, which works when YouTube's links don't but can't seek: the song starts over.
        const url = step === 0 ? playUrl(it.track) : streamUrl(it.track.videoId, "pipe");
        el.src = url;
        assign(el, it.track.videoId, url);
        quiet();
        if (step === 0 && at > 0) el.addEventListener("loadedmetadata", () => audio === el && (el.currentTime = at), { once: true });
        el.play().catch(() => {});
      });
    }
    return;
  }
  if (++failedInARow >= MAX_FAILED_IN_A_ROW) {
    // Song after song failing is the server's link to YouTube (blocked or rate-limited), not the
    // songs: skipping on would run through the queue and keep YouTube's block going.
    failedInARow = 0;
    audio.pause();
    set({ playing: false, buffering: false });
    get().toastMsg("Several songs in a row couldn't play, so playback stopped. YouTube may be blocking the server for a while.");
    return;
  }
  get().toastMsg(`Couldn't play “${it.track.title}”, skipping`);
  next(true);
});

// ---- media session (lock screen / headphones / car) ---------------------------------------

function updateMediaSession(t: Track) {
  if (!("mediaSession" in navigator)) return;
  navigator.mediaSession.metadata = new MediaMetadata({
    title: t.title,
    artist: t.artist,
    album: t.album ?? "",
    artwork: t.thumbnail ? [{ src: t.thumbnail, sizes: "544x544", type: "image/jpeg" }] : [],
  });
}

if ("mediaSession" in navigator) {
  const ms = navigator.mediaSession;
  ms.setActionHandler("play", () => play());
  ms.setActionHandler("pause", () => pause());
  ms.setActionHandler("previoustrack", () => previous());
  ms.setActionHandler("nexttrack", () => next(true));
  ms.setActionHandler("seekto", (d) => d.seekTime != null && seek(d.seekTime));
  ms.setActionHandler("seekbackward", (d) => seek(audio.currentTime - (d.seekOffset ?? 10)));
  ms.setActionHandler("seekforward", (d) => seek(audio.currentTime + (d.seekOffset ?? 10)));
}

// ---- public controls ------------------------------------------------------------------------

async function apply(p: Promise<Queue>) {
  try {
    get().setQueue(await p);
  } catch (e) {
    pendingVideoId = null;
    get().toastMsg((e as Error).message);
  }
}

export function play() {
  const it = current();
  if (!it) return;
  resumeAudioContext();
  if (isTailnet() || isDownloaded(it.track.videoId)) unlockAudio();
  failedInARow = 0;
  // `error`: it failed to load (e.g. while this device sat paused): load it afresh.
  if (it.uid !== loadedUid || isSilent() || !audio.src || audio.error) {
    const resumeAt = pendingSeek?.videoId === it.track.videoId ? pendingSeek.time : undefined;
    loadedUid = it.uid;
    beginSession(it.track);
    setSrc(it.track, true, 0, resumeAt);
    return;
  }
  if (pendingSeek && audio.readyState >= 1) {
    tryApplyPendingSeek(audio);
  }
  const rate = getAudioEffectsState().playbackSpeed;
  if (Math.abs(audio.playbackRate - rate) > 0.001) audio.playbackRate = rate;
  audio.play().catch(() => {});
}

export function pause() {
  saveResumePos(true);
  endFade();
  // Every element: pause means silence, whatever else may have started.
  for (const el of els) el.pause();
}

export function toggle() {
  if (audio.paused) {
    resumeAudioContext();
    play();
  } else {
    pause();
  }
}

configureSleepTimer({
  onPause: () => {
    pause();
    setSleepFadeFactor(1);
  },
  onFadeFactor: (f) => setSleepFadeFactor(f),
});

/** Where the last seek went: shown while the element is still getting there. */
let seekTarget: { el: HTMLAudioElement; t: number } | null = null;
/**
 * The position to show. Mid-seek it's the target: Safari can report the old spot until the new
 * one has loaded (HLS fetches its segment first), and the bar jumping back looked like the tap
 * hadn't worked.
 */
function shownTime() {
  const s = seekTarget;
  if (s && s.el === audio && audio.seeking) return s.t;
  seekTarget = null;
  if (pendingSeek && activeVideoId === pendingSeek.videoId && audio.currentTime < 0.5) {
    return pendingSeek.time;
  }
  return audio.currentTime;
}

export function seek(t: number) {
  if (!isFinite(t)) return;
  pendingSeek = null;
  endFade();
  quiet();
  const to = Math.max(0, Math.min(t, isFinite(audio.duration) ? audio.duration - 0.5 : t));
  audio.currentTime = to;
  seekTarget = { el: audio, t: to };
  set({ position: to });
}

/** `fadeSeconds`: crossfade into it (used near the end of a song when crossfade is on). */
export function next(auto = false, fadeSeconds = 0) {
  const q = get().queue;
  if (!q) return;
  let nextIdx = q.index + 1;
  if (isOfflineMode() && auto) {
    // In offline mode on natural track end, skip ahead to the next locally playable track.
    while (nextIdx < q.items.length) {
      const vid = q.items[nextIdx].track.videoId;
      if (isDownloaded(vid) || localUrl(vid)) break;
      nextIdx++;
    }
  }
  const n = q.items[nextIdx];
  if (!n) {
    if (q.repeatMode === "all" && q.items.length > 0) {
      if (q.items.length === 1 && q.index === 0) {
        beginSession(q.items[0].track);
        seek(0);
        audio.play().catch(() => {});
        return;
      }
      const first = q.items[0];
      prime(first.track, fadeSeconds, auto);
      apply(api.queue.setIndex(0));
      return;
    }
    if (!auto) get().toastMsg("End of queue");
    audio.pause();
    return;
  }
  prime(n.track, fadeSeconds, auto);
  apply(api.queue.setIndex(nextIdx));
}

export function previous() {
  const q = get().queue;
  if (!q) return;
  if (audio.currentTime > 4 || q.index === 0) {
    seek(0);
    return;
  }
  prime(q.items[q.index - 1].track);
  apply(api.queue.setIndex(q.index - 1));
}

export function jumpTo(index: number) {
  const q = get().queue;
  const it = q?.items[index];
  if (!it) return;
  prime(it.track);
  apply(api.queue.setIndex(index));
}

/** Replace the queue with `tracks` and start at `index`. */
export function playTracks(tracks: Track[], index = 0) {
  if (!tracks.length) return;
  prime(tracks[index]);
  apply(api.queue.replace(tracks, index));
}

/** Load a transferred queue from another device, respecting `autoPlay` and seeking reliably once ready. */
export function loadTransferredTracks(
  tracks: Track[],
  index = 0,
  opts: { autoPlay?: boolean; position?: number } = {},
) {
  if (!tracks.length) return;
  const idx = Math.max(0, Math.min(index, tracks.length - 1));
  const track = tracks[idx];
  const autoPlay = opts.autoPlay !== false;
  const startAt =
    typeof opts.position === "number" && isFinite(opts.position) && opts.position > 0.5 ? opts.position : undefined;
  failedInARow = 0;
  pendingVideoId = track.videoId;
  if (autoPlay) {
    resumeAudioContext();
    if (isTailnet() || isDownloaded(track.videoId)) unlockAudio();
  }
  beginSession(track);
  setSrc(track, autoPlay, 0, startAt);
  apply(api.queue.replace(tracks, idx));
}

/** Play a single track followed by an automatic radio (YouTube Music + Last.fm). */
export function playRadio(track: Track) {
  const cur = current();
  if (cur && cur.track.videoId === track.videoId) {
    // Keep the current song playing uninterrupted while replacing upcoming tracks.
    apply(api.queue.radio(track));
    return;
  }
  prime(track);
  apply(api.queue.radio(track));
}

export function setRepeat(mode: RepeatMode) {
  apply(api.queue.repeat(mode));
}

export function cycleRepeat() {
  const cur = get().queue?.repeatMode ?? "off";
  const nextMode: RepeatMode = cur === "off" ? "all" : cur === "all" ? "one" : "off";
  setRepeat(nextMode);
}

export function clearQueue(all = false) {
  apply(api.queue.clear(all));
}

export function enqueue(tracks: Track[], at: InsertAt = "end") {
  if (!tracks.length) return;
  const wasEmpty = !get().queue?.items.length;
  if (at === "now" || wasEmpty) prime(tracks[0]);
  apply(api.queue.add(tracks, at));
  if (at === "next") get().toastMsg(tracks.length > 1 ? `${tracks.length} tracks will play next` : "Playing next");
  if (at === "end" && !wasEmpty) get().toastMsg(tracks.length > 1 ? `Added ${tracks.length} tracks to queue` : "Added to queue");
}

export function queueOp(p: Promise<Queue>) {
  return apply(p);
}

// ---- sync with server --------------------------------------------------------------------------

/** Server-sent events over apiFetch, so it works through the in-page tailnet too. */
async function eventLoop() {
  for (;;) {
    try {
      const res = await apiFetch("/events", { headers: { accept: "text/event-stream" } });
      if (!res.ok || !res.body) throw new Error(`events: ${res.status}`);
      // Songs with no audio: the full list on (re)connecting, then changes as events.
      api
        .missing()
        .then((ids) => set({ missing: new Set(ids) }))
        .catch(() => {});
      const reader = res.body.pipeThrough(new TextDecoderStream()).getReader();
      let buf = "";
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += value;
        let idx;
        while ((idx = buf.indexOf("\n\n")) >= 0) {
          const block = buf.slice(0, idx);
          buf = buf.slice(idx + 2);
          const data = block
            .split("\n")
            .filter((l) => l.startsWith("data:"))
            .map((l) => l.slice(5).trimStart())
            .join("\n");
          if (!data) continue;
          try {
            const ev = JSON.parse(data);
            if (ev.type === "queue") get().setQueue(ev.queue);
            if (ev.type === "import") set((s) => ({ importTick: s.importTick + 1 }));
            if (ev.type === "profile") loadProfile();
            if (ev.type === "player" && typeof ev.deviceId === "string") playerEvent(ev.deviceId);
            if (ev.type === "missing")
              set((s) => {
                const m = new Set(s.missing);
                if (ev.missing) m.add(ev.videoId);
                else m.delete(ev.videoId);
                return { missing: m };
              });
          } catch {
            /* ignore */
          }
        }
      }
    } catch {
      /* reconnect below */
    }
    await new Promise((r) => setTimeout(r, 3000));
  }
}

let started = false;

export async function initPlayer() {
  if (started) return;
  started = true;
  void refreshArtworkOverrides();
  try {
    const q = await api.queue.get();
    // Don't autoplay on load; just show where we left off.
    const it = q.items[q.index];
    if (it) {
      followedProfile = q.profile;
      const saved = readSavedResumePos(q.profile);
      const resumeAt =
        saved && saved.uid === it.uid && saved.videoId === it.track.videoId && saved.time > 5 ? saved.time : undefined;
      loadedUid = it.uid;
      beginSession(it.track);
      setSrc(it.track, false, 0, resumeAt);
      set({ buffering: false });
    }
    get().setQueue(q);
  } catch {
    /* unauthorized or offline; UI handles it */
  }
  eventLoop();
  window.addEventListener("pagehide", () => saveResumePos(true));
  // Re-sync whenever the app comes back to the foreground (streams may have been suspended).
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "hidden") {
      saveResumePos(true);
    } else if (document.visibilityState === "visible") {
      api.queue.get().then(get().setQueue).catch(() => {});
    }
  });
}
