import { create } from "zustand";
import { api, type AudioSource, type Queue, type Track } from "./api";
import { setArtworkOverridesMap } from "./artworkOverrides";

export type LyricsPrefs = {
  showButton: boolean;
  preferSynced: boolean;
};

const LYRICS_PREFS_KEY = "ytp.lyricsPrefs";
const DEFAULT_LYRICS_PREFS: LyricsPrefs = { showButton: true, preferSynced: true };

function readLyricsPrefs(): LyricsPrefs {
  if (typeof localStorage === "undefined") return { ...DEFAULT_LYRICS_PREFS };
  try {
    const raw = localStorage.getItem(LYRICS_PREFS_KEY);
    if (!raw) return { ...DEFAULT_LYRICS_PREFS };
    const parsed = JSON.parse(raw) as Partial<LyricsPrefs>;
    return {
      showButton: typeof parsed.showButton === "boolean" ? parsed.showButton : DEFAULT_LYRICS_PREFS.showButton,
      preferSynced: typeof parsed.preferSynced === "boolean" ? parsed.preferSynced : DEFAULT_LYRICS_PREFS.preferSynced,
    };
  } catch {
    return { ...DEFAULT_LYRICS_PREFS };
  }
}

function saveLyricsPrefs(prefs: LyricsPrefs) {
  if (typeof localStorage === "undefined") return;
  try {
    localStorage.setItem(LYRICS_PREFS_KEY, JSON.stringify(prefs));
  } catch {
    /* ignore storage errors */
  }
}

type State = {
  queue: Queue | null;
  playing: boolean;
  buffering: boolean;
  position: number;
  duration: number;
  source: AudioSource | null;
  /** Loaded parts of the current track, in seconds. */
  buffered: [number, number][];
  /** Bitrate (kbps) of the current track's stream, when known. */
  streamKbps: number | null;
  /** Bitrate budget new streams are requested with (null: no limit). See quality.ts. */
  qualityBudget: number | null;
  /** Measured speed of the connection to the server (kbps), once measured. */
  netKbps: number | null;
  /** Master volume on this device, 0–1 (always 1 on phones and tablets). See player.ts. */
  volume: number;
  nowPlayingOpen: boolean;
  menuTrack: Track | null;
  playlistPickerTracks: Track[] | null;
  /** Song whose audio source is being chosen (see AudioSourceSheet). */
  plexMatchTrack: Track | null;
  audioEffectsOpen: boolean;
  sleepTimerOpen: boolean;
  connectOpen: boolean;
  trackInfoOf: Track | null;
  artworkPickerOf: Track | null;
  lyricsShareOf: Track | null;
  lyricsPrefs: LyricsPrefs;
  toast: { id: number; text: string } | null;
  importTick: number;
  /** Songs nothing can play right now (no library copy, no YouTube match, or the video is gone). */
  missing: Set<string>;

  setQueue: (q: Queue) => void;
  toastMsg: (text: string) => void;
  openMenu: (t: Track | null) => void;
  pickPlaylist: (tracks: Track[] | null) => void;
  choosePlexVersion: (t: Track | null) => void;
  setNowPlaying: (open: boolean) => void;
  openAudioEffects: () => void;
  closeAudioEffects: () => void;
  openSleepTimer: () => void;
  closeSleepTimer: () => void;
  openConnect: () => void;
  closeConnect: () => void;
  openTrackInfo: (t: Track) => void;
  closeTrackInfo: () => void;
  openArtworkPicker: (t: Track) => void;
  closeArtworkPicker: () => void;
  openLyricsShare: (t: Track) => void;
  closeLyricsShare: () => void;
  setLyricsPrefs: (patch: Partial<LyricsPrefs>) => void;
};

export const useStore = create<State>((set, get) => ({
  queue: null,
  playing: false,
  buffering: false,
  position: 0,
  duration: 0,
  source: null,
  buffered: [],
  streamKbps: null,
  qualityBudget: null,
  netKbps: null,
  volume: 1,
  nowPlayingOpen: false,
  menuTrack: null,
  playlistPickerTracks: null,
  plexMatchTrack: null,
  audioEffectsOpen: false,
  sleepTimerOpen: false,
  connectOpen: false,
  trackInfoOf: null,
  artworkPickerOf: null,
  lyricsShareOf: null,
  lyricsPrefs: readLyricsPrefs(),
  toast: null,
  importTick: 0,
  missing: new Set(),

  setQueue: (q) => {
    const cur = get().queue;
    // Responses and SSE events can arrive out of order; keep the newest.
    // (The server bumps the version on profile switches too.)
    if (cur && q.version < cur.version) return;
    set({ queue: q });
  },
  toastMsg: (text) => {
    const id = Date.now();
    set({ toast: { id, text } });
    setTimeout(() => {
      if (get().toast?.id === id) set({ toast: null });
    }, 2800);
  },
  openMenu: (t) => set({ menuTrack: t }),
  pickPlaylist: (tracks) => set({ playlistPickerTracks: tracks, menuTrack: null }),
  choosePlexVersion: (t) => set({ plexMatchTrack: t, menuTrack: null }),
  setNowPlaying: (open) => set({ nowPlayingOpen: open }),
  openAudioEffects: () => set({ audioEffectsOpen: true, menuTrack: null }),
  closeAudioEffects: () => set({ audioEffectsOpen: false }),
  openSleepTimer: () => set({ sleepTimerOpen: true, menuTrack: null }),
  closeSleepTimer: () => set({ sleepTimerOpen: false }),
  openConnect: () => set({ connectOpen: true, menuTrack: null }),
  closeConnect: () => set({ connectOpen: false }),
  openTrackInfo: (t) => set({ trackInfoOf: t, menuTrack: null }),
  closeTrackInfo: () => set({ trackInfoOf: null }),
  openArtworkPicker: (t) => set({ artworkPickerOf: t, menuTrack: null }),
  closeArtworkPicker: () => set({ artworkPickerOf: null }),
  openLyricsShare: (t) => set({ lyricsShareOf: t, menuTrack: null }),
  closeLyricsShare: () => set({ lyricsShareOf: null }),
  setLyricsPrefs: (patch) => {
    const next = { ...get().lyricsPrefs, ...patch };
    saveLyricsPrefs(next);
    set({ lyricsPrefs: next });
  },
}));

export const currentTrack = (s: State) => (s.queue ? s.queue.items[s.queue.index]?.track ?? null : null);

let overridesInflight: Promise<void> | null = null;

/** Fetches all server-stored per-track artwork overrides and updates the shared local store. */
export async function refreshArtworkOverrides(): Promise<void> {
  if (overridesInflight) return overridesInflight;
  overridesInflight = api
    .artworkOverrides()
    .then((res) => {
      if (res && res.overrides) {
        setArtworkOverridesMap(res.overrides);
      }
    })
    .catch(() => {
      /* offline or unauthorized; keep cached map */
    })
    .finally(() => {
      overridesInflight = null;
    });
  return overridesInflight;
}
