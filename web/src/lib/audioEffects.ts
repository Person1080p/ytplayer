import { useSyncExternalStore } from "react";

export type EQPresetId =
  | "flat"
  | "bassBoost"
  | "vocalClarity"
  | "electronic"
  | "rock"
  | "acoustic"
  | "trebleBoost"
  | "lateNight"
  | "custom";

export type EQPresetDef = {
  id: EQPresetId;
  label: string;
  bands: readonly [number, number, number, number, number, number];
};

export type AudioEffectsState = {
  eqEnabled: boolean;
  eqPreset: EQPresetId;
  eqBands: number[];
  playbackSpeed: number;
  loudnessNormalization: boolean;
  monoAudio: boolean;
  stereoBalance: number;
};

/** 6-band graphic equalizer center frequencies (Hz), matching iOS AudioDSP.swift. */
export const EQ_FREQS = [60, 230, 910, 3600, 7500, 14000] as const;

/** Short labels for each EQ band. */
export const EQ_LABELS = ["60", "230", "910", "3.6k", "7.5k", "14k"] as const;

/** Gain range and step in decibels. */
export const EQ_MIN_DB = -12;
export const EQ_MAX_DB = 12;
export const EQ_STEP_DB = 0.5;

/** Playback speed presets matching iOS AudioEffectsSheet.swift. */
export const SPEED_PRESETS = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0] as const;

/** 9 EQ presets matching iOS AudioEffectsSheet.swift. */
export const EQ_PRESETS: readonly EQPresetDef[] = [
  { id: "flat", label: "Flat", bands: [0, 0, 0, 0, 0, 0] },
  { id: "bassBoost", label: "Bass Boost", bands: [6, 4.5, 1, 0, 0.5, 1] },
  { id: "vocalClarity", label: "Vocal Clarity", bands: [-2, -1, 3, 4.5, 2.5, 0.5] },
  { id: "electronic", label: "Electronic", bands: [5, 3, -1, 2, 4, 4.5] },
  { id: "rock", label: "Rock", bands: [4, 2.5, -1, 2.5, 4, 3] },
  { id: "acoustic", label: "Acoustic", bands: [2, 1.5, 1, 2.5, 3, 1.5] },
  { id: "trebleBoost", label: "Treble Boost", bands: [0, 0, 1, 3, 5, 6] },
  { id: "lateNight", label: "Late Night", bands: [3, 2, 0.5, 1, -2, -3.5] },
  { id: "custom", label: "Custom", bands: [0, 0, 0, 0, 0, 0] },
] as const;

const PRESET_BY_ID: Record<EQPresetId, EQPresetDef> = Object.fromEntries(
  EQ_PRESETS.map((p) => [p.id, p]),
) as Record<EQPresetId, EQPresetDef>;

const STORAGE_KEY = "ytp.audioEffects.v1";
const TARGET_LUFS = -14;
const MIN_LOUDNESS_GAIN = 0.25;
const MAX_LOUDNESS_GAIN = 2.5;
const EQ_Q = 1.4;

const DEFAULT_STATE: AudioEffectsState = {
  eqEnabled: false,
  eqPreset: "flat",
  eqBands: [0, 0, 0, 0, 0, 0],
  playbackSpeed: 1.0,
  loudnessNormalization: true,
  monoAudio: false,
  stereoBalance: 0,
};

function clamp(v: number, min: number, max: number): number {
  if (!Number.isFinite(v)) return min;
  return Math.max(min, Math.min(max, v));
}

function clampBand(db: number): number {
  const snapped = Math.round(clamp(db, EQ_MIN_DB, EQ_MAX_DB) / EQ_STEP_DB) * EQ_STEP_DB;
  return Object.is(snapped, -0) ? 0 : snapped;
}

function normalizeBands(bands: unknown): number[] {
  const arr = Array.isArray(bands) ? bands : [];
  return EQ_FREQS.map((_, i) => clampBand(typeof arr[i] === "number" ? arr[i] : 0));
}

function isValidPreset(v: unknown): v is EQPresetId {
  return typeof v === "string" && Object.prototype.hasOwnProperty.call(PRESET_BY_ID, v);
}

function loadInitialState(): AudioEffectsState {
  if (typeof localStorage === "undefined") return { ...DEFAULT_STATE, eqBands: [...DEFAULT_STATE.eqBands] };
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (!raw) return { ...DEFAULT_STATE, eqBands: [...DEFAULT_STATE.eqBands] };
    const parsed = JSON.parse(raw) as Partial<AudioEffectsState>;
    return {
      eqEnabled: typeof parsed.eqEnabled === "boolean" ? parsed.eqEnabled : DEFAULT_STATE.eqEnabled,
      eqPreset: isValidPreset(parsed.eqPreset) ? parsed.eqPreset : DEFAULT_STATE.eqPreset,
      eqBands: normalizeBands(parsed.eqBands),
      playbackSpeed:
        typeof parsed.playbackSpeed === "number" && Number.isFinite(parsed.playbackSpeed)
          ? clamp(Math.round(parsed.playbackSpeed * 20) / 20, 0.5, 2.0)
          : DEFAULT_STATE.playbackSpeed,
      loudnessNormalization:
        typeof parsed.loudnessNormalization === "boolean"
          ? parsed.loudnessNormalization
          : DEFAULT_STATE.loudnessNormalization,
      monoAudio: typeof parsed.monoAudio === "boolean" ? parsed.monoAudio : DEFAULT_STATE.monoAudio,
      stereoBalance:
        typeof parsed.stereoBalance === "number" && Number.isFinite(parsed.stereoBalance)
          ? clamp(Math.round(parsed.stereoBalance * 20) / 20, -1, 1)
          : DEFAULT_STATE.stereoBalance,
    };
  } catch {
    return { ...DEFAULT_STATE, eqBands: [...DEFAULT_STATE.eqBands] };
  }
}

function saveState(s: AudioEffectsState) {
  if (typeof localStorage === "undefined") return;
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(s));
  } catch {
    // Private browsing or quota exceeded: keep state in memory.
  }
}

let state: AudioEffectsState = loadInitialState();
let currentLoudnessDb: number | null = null;
const listeners = new Set<() => void>();

function emit() {
  saveState(state);
  applyPlaybackRateToAll();
  if (audioCtx || (hasUserActivity && needsAudioGraph())) {
    ensureAudioGraph();
    syncGraphParameters();
  }
  for (const l of listeners) l();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** Current audio effects snapshot (for non-React callers). */
export function getAudioEffectsState(): AudioEffectsState {
  return state;
}

/** React hook subscribing to audio effects state. */
export function useAudioEffects(): AudioEffectsState {
  return useSyncExternalStore(subscribe, getAudioEffectsState, getAudioEffectsState);
}

/** True when any audible user-toggled effect (EQ, speed, mono, or balance) is active. */
export function isAnyEffectActive(s: AudioEffectsState = state): boolean {
  const eqActive = s.eqEnabled && s.eqBands.some((b) => Math.abs(b) >= 0.05);
  const speedActive = Math.abs(s.playbackSpeed - 1.0) >= 0.01;
  const balanceActive = Math.abs(s.stereoBalance) > 0.01;
  return eqActive || speedActive || s.monoAudio || balanceActive;
}

// ---- Web Audio API graph ------------------------------------------------------------------

type WebAudioWindow = Window & {
  webkitAudioContext?: typeof AudioContext;
};

type PitchAudioElement = HTMLAudioElement & {
  preservesPitch?: boolean;
  mozPreservesPitch?: boolean;
  webkitPreservesPitch?: boolean;
};

const attachedElements = new Set<HTMLAudioElement>();
const elementSources = new WeakMap<HTMLAudioElement, MediaElementAudioSourceNode>();
const elementListenersBound = new WeakSet<HTMLAudioElement>();

let audioCtx: AudioContext | null = null;
let inputBus: GainNode | null = null;
let eqFilters: BiquadFilterNode[] = [];
let loudnessGainNode: GainNode | null = null;
let compressorNode: DynamicsCompressorNode | null = null;
let monoNode: GainNode | null = null;
let pannerNode: StereoPannerNode | null = null;
let graphFailed = false;
let hasUserActivity = false;

function needsAudioGraph(): boolean {
  const eqNeeded = state.eqEnabled && state.eqBands.some((b) => Math.abs(b) >= 0.05);
  const loudnessNeeded =
    state.loudnessNormalization &&
    currentLoudnessDb !== null &&
    Number.isFinite(currentLoudnessDb) &&
    Math.abs(TARGET_LUFS - currentLoudnessDb) >= 0.05;
  const balanceNeeded = Math.abs(state.stereoBalance) > 0.01;
  return eqNeeded || loudnessNeeded || state.monoAudio || balanceNeeded;
}

function applyPlaybackRate(el: HTMLAudioElement) {
  const pitchEl = el as PitchAudioElement;
  try {
    if ("preservesPitch" in pitchEl) pitchEl.preservesPitch = true;
    if ("mozPreservesPitch" in pitchEl) pitchEl.mozPreservesPitch = true;
    if ("webkitPreservesPitch" in pitchEl) pitchEl.webkitPreservesPitch = true;
    el.defaultPlaybackRate = state.playbackSpeed;
    el.playbackRate = state.playbackSpeed;
  } catch {
    // Ignore elements that disallow playbackRate updates in current readyState.
  }
}

function applyPlaybackRateToAll() {
  for (const el of attachedElements) applyPlaybackRate(el);
}

function connectElementToGraph(el: HTMLAudioElement) {
  if (!audioCtx || !inputBus || elementSources.has(el)) return;
  try {
    const src = audioCtx.createMediaElementSource(el);
    src.connect(inputBus);
    elementSources.set(el, src);
  } catch {
    // Element may already be bound to another context or unsupported in this browser.
  }
}

function ensureAudioGraph(): boolean {
  if (graphFailed || typeof window === "undefined") return false;
  if (audioCtx) {
    for (const el of attachedElements) connectElementToGraph(el);
    return true;
  }
  const Ctor = window.AudioContext ?? (window as WebAudioWindow).webkitAudioContext;
  if (!Ctor) {
    graphFailed = true;
    return false;
  }
  try {
    const ctx = new Ctor();
    const bus = ctx.createGain();
    const filters = EQ_FREQS.map((freq) => {
      const f = ctx.createBiquadFilter();
      f.type = "peaking";
      f.frequency.value = freq;
      f.Q.value = EQ_Q;
      f.gain.value = 0;
      return f;
    });
    const gain = ctx.createGain();
    gain.gain.value = 1;

    const comp = ctx.createDynamicsCompressor();
    comp.threshold.value = 0;
    comp.knee.value = 0;
    comp.ratio.value = 1;
    comp.attack.value = 0.003;
    comp.release.value = 0.15;

    const mono = ctx.createGain();
    mono.gain.value = 1;
    mono.channelInterpretation = "speakers";

    let panner: StereoPannerNode | null = null;
    if (typeof ctx.createStereoPanner === "function") {
      panner = ctx.createStereoPanner();
      panner.pan.value = 0;
    }

    // Wire chain: inputBus -> 6 peaking EQ bands -> loudnessGain -> compressor -> mono -> [panner] -> destination
    let prev: AudioNode = bus;
    for (const f of filters) {
      prev.connect(f);
      prev = f;
    }
    prev.connect(gain);
    gain.connect(comp);
    comp.connect(mono);
    if (panner) {
      mono.connect(panner);
      panner.connect(ctx.destination);
    } else {
      mono.connect(ctx.destination);
    }

    audioCtx = ctx;
    inputBus = bus;
    eqFilters = filters;
    loudnessGainNode = gain;
    compressorNode = comp;
    monoNode = mono;
    pannerNode = panner;

    for (const el of attachedElements) connectElementToGraph(el);
    syncGraphParameters();
    return true;
  } catch {
    graphFailed = true;
    return false;
  }
}

function computeLoudnessGain(): number {
  if (!state.loudnessNormalization || currentLoudnessDb === null || !Number.isFinite(currentLoudnessDb)) {
    return 1.0;
  }
  const raw = Math.pow(10, (TARGET_LUFS - currentLoudnessDb) / 20);
  return clamp(raw, MIN_LOUDNESS_GAIN, MAX_LOUDNESS_GAIN);
}

function syncGraphParameters() {
  if (!audioCtx || !loudnessGainNode || !compressorNode || !monoNode) return;
  const now = audioCtx.currentTime;
  const smooth = 0.015;

  let anyEqBoost = false;
  for (let i = 0; i < eqFilters.length; i++) {
    const db = state.eqEnabled ? clampBand(state.eqBands[i] ?? 0) : 0;
    if (db > 0.05) anyEqBoost = true;
    eqFilters[i].gain.setTargetAtTime(db, now, smooth);
  }

  const normGain = computeLoudnessGain();
  loudnessGainNode.gain.setTargetAtTime(normGain, now, smooth);

  // Enable soft peak limiting when loudness normalization is active or EQ boosts signal.
  const limitActive = (state.loudnessNormalization && currentLoudnessDb !== null) || anyEqBoost || normGain > 1.001;
  if (limitActive) {
    compressorNode.threshold.setTargetAtTime(-1.5, now, smooth);
    compressorNode.knee.setTargetAtTime(6, now, smooth);
    compressorNode.ratio.setTargetAtTime(12, now, smooth);
    compressorNode.attack.setTargetAtTime(0.003, now, smooth);
    compressorNode.release.setTargetAtTime(0.15, now, smooth);
  } else {
    compressorNode.threshold.setTargetAtTime(0, now, smooth);
    compressorNode.knee.setTargetAtTime(0, now, smooth);
    compressorNode.ratio.setTargetAtTime(1, now, smooth);
  }

  try {
    if (state.monoAudio) {
      monoNode.channelCount = 1;
      monoNode.channelCountMode = "explicit";
    } else {
      monoNode.channelCount = 2;
      monoNode.channelCountMode = "max";
    }
  } catch {
    // Some browsers restrict channelCountMode changes dynamically.
  }

  if (pannerNode) {
    pannerNode.pan.setTargetAtTime(clamp(state.stereoBalance, -1, 1), now, smooth);
  }
}

/**
 * Registers `<audio>` elements with the audio effects manager.
 * Applies playback speed & pitch preservation immediately, and lazily wires the Web Audio API
 * graph only when effects are active and playback starts (preserving native iOS Safari behavior).
 */
export function attachAudioElements(els: HTMLAudioElement[]): void {
  for (const el of els) {
    attachedElements.add(el);
    applyPlaybackRate(el);
    if (!elementListenersBound.has(el)) {
      elementListenersBound.add(el);
      el.addEventListener("loadedmetadata", () => applyPlaybackRate(el));
      el.addEventListener("play", () => {
        applyPlaybackRate(el);
        resumeAudioContext();
      });
    }
    if (audioCtx) {
      connectElementToGraph(el);
    }
  }
}

/**
 * Resumes (and lazily initializes, if any DSP effect is needed) the Web Audio `AudioContext`.
 * Call inside user-initiated play gestures so Safari/Chrome unlock audio output cleanly.
 */
export function resumeAudioContext(): void {
  hasUserActivity = true;
  if (!audioCtx && needsAudioGraph()) {
    ensureAudioGraph();
  }
  if (audioCtx && audioCtx.state === "suspended") {
    void audioCtx.resume().catch(() => {});
  }
}

/**
 * Sets the current track's measured loudness in LUFS (e.g. `-14`), or `null` when unknown.
 * Recomputes loudness normalization gain against the `-14 LUFS` target.
 */
export function setTrackLoudnessDb(db: number | null): void {
  const next = db !== null && Number.isFinite(db) ? db : null;
  if (currentLoudnessDb === next) return;
  currentLoudnessDb = next;
  if (audioCtx || (hasUserActivity && needsAudioGraph())) {
    ensureAudioGraph();
    syncGraphParameters();
  }
}

// ---- Setters ------------------------------------------------------------------------------

export function setEqEnabled(eqEnabled: boolean): void {
  if (state.eqEnabled === eqEnabled) return;
  hasUserActivity = true;
  state = { ...state, eqEnabled };
  emit();
  if (audioCtx?.state === "suspended") void audioCtx.resume().catch(() => {});
}

export function setEqPreset(eqPreset: EQPresetId): void {
  if (!isValidPreset(eqPreset)) return;
  hasUserActivity = true;
  const preset = PRESET_BY_ID[eqPreset];
  const nextBands = eqPreset === "custom" ? [...state.eqBands] : [...preset.bands];
  const nextEnabled = eqPreset !== "flat" && eqPreset !== "custom" ? true : state.eqEnabled;
  state = {
    ...state,
    eqPreset,
    eqBands: nextBands,
    eqEnabled: nextEnabled,
  };
  emit();
  if (audioCtx?.state === "suspended") void audioCtx.resume().catch(() => {});
}

export function setEqBand(index: number, gainDb: number): void {
  if (index < 0 || index >= EQ_FREQS.length) return;
  hasUserActivity = true;
  const clamped = clampBand(gainDb);
  const nextBands = [...state.eqBands];
  nextBands[index] = clamped;
  state = {
    ...state,
    eqBands: nextBands,
    eqPreset: "custom",
    eqEnabled: true,
  };
  emit();
  if (audioCtx?.state === "suspended") void audioCtx.resume().catch(() => {});
}

export function resetEq(): void {
  state = {
    ...state,
    eqPreset: "flat",
    eqBands: [0, 0, 0, 0, 0, 0],
  };
  emit();
}

export function setPlaybackSpeed(speed: number): void {
  const next = clamp(Math.round(speed * 20) / 20, 0.5, 2.0);
  if (Math.abs(state.playbackSpeed - next) < 0.001) return;
  state = { ...state, playbackSpeed: next };
  emit();
}

export function setLoudnessNormalization(loudnessNormalization: boolean): void {
  if (state.loudnessNormalization === loudnessNormalization) return;
  hasUserActivity = true;
  state = { ...state, loudnessNormalization };
  emit();
  if (audioCtx?.state === "suspended") void audioCtx.resume().catch(() => {});
}

export function setMonoAudio(monoAudio: boolean): void {
  if (state.monoAudio === monoAudio) return;
  hasUserActivity = true;
  state = { ...state, monoAudio };
  emit();
  if (audioCtx?.state === "suspended") void audioCtx.resume().catch(() => {});
}

export function setStereoBalance(balance: number): void {
  const raw = clamp(balance, -1, 1);
  const snapped = Math.abs(raw) < 0.04 ? 0 : Math.round(raw * 20) / 20;
  const next = Object.is(snapped, -0) ? 0 : snapped;
  if (Math.abs(state.stereoBalance - next) < 0.001) return;
  hasUserActivity = true;
  state = { ...state, stereoBalance: next };
  emit();
  if (audioCtx?.state === "suspended") void audioCtx.resume().catch(() => {});
}

export function resetAllEffects(): void {
  state = { ...DEFAULT_STATE, eqBands: [...DEFAULT_STATE.eqBands] };
  emit();
}
