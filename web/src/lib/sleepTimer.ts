import { useSyncExternalStore } from "react";

export type SleepTimerMode = "off" | "countdown" | "endOfTrack";

export type SleepTimerSnapshot = {
  mode: SleepTimerMode;
  remainingSeconds: number | null;
  endAt: number | null;
  active: boolean;
  label: string | null;
};

export type SleepTimerCallbacks = {
  /** Invoked when the sleep timer expires or triggers at end-of-track. */
  onPause?: () => void;
  /** Invoked during the final 10-second fade-out (`1.0` -> `0.0`), then restored to `1.0`. */
  onFadeFactor?: (factor: number) => void;
};

/** Standard countdown duration presets in minutes (matches iOS SleepTimerSheet.swift). */
export const SLEEP_TIMER_PRESETS = [5, 10, 15, 30, 45, 60, 90] as const;

const FADE_DURATION_SEC = 10;

let mode: SleepTimerMode = "off";
let endAtMs: number | null = null;
let tickTimer: ReturnType<typeof setTimeout> | null = null;
let lastFadeFactor = 1;
let callbacks: SleepTimerCallbacks = {};

let snapshot: SleepTimerSnapshot = {
  mode: "off",
  remainingSeconds: null,
  endAt: null,
  active: false,
  label: null,
};

const listeners = new Set<() => void>();

/** Formats a countdown duration in seconds as `M:SS` or `H:MM:SS`. */
export function formatSleepRemaining(sec: number): string {
  const total = Math.ceil(Math.max(0, Number.isFinite(sec) ? sec : 0));
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor((total % 3600) / 60);
  const seconds = total % 60;
  const ss = String(seconds).padStart(2, "0");
  if (hours > 0) {
    return `${hours}:${String(minutes).padStart(2, "0")}:${ss}`;
  }
  return `${minutes}:${ss}`;
}

function computeFadeFactor(nowMs: number): number {
  if (mode !== "countdown" || endAtMs === null) return 1;
  const remainingSec = (endAtMs - nowMs) / 1000;
  if (remainingSec <= 0) return 0;
  if (remainingSec >= FADE_DURATION_SEC) return 1;
  // Raised-cosine curve matching iOS SleepTimerState.fadeVolume.
  const t = remainingSec / FADE_DURATION_SEC;
  const smooth = 0.5 * (1 - Math.cos(Math.PI * t));
  return Math.max(0, Math.min(1, smooth));
}

function reportFadeFactor(factor: number, force = false) {
  const clamped = Math.max(0, Math.min(1, factor));
  if (!force && Math.abs(clamped - lastFadeFactor) < 0.002) return;
  lastFadeFactor = clamped;
  callbacks.onFadeFactor?.(clamped);
}

function computeSnapshot(nowMs: number): SleepTimerSnapshot {
  if (mode === "off") {
    return { mode: "off", remainingSeconds: null, endAt: null, active: false, label: null };
  }
  if (mode === "endOfTrack") {
    return { mode: "endOfTrack", remainingSeconds: null, endAt: null, active: true, label: "End of track" };
  }
  const remSec = endAtMs !== null ? Math.max(0, (endAtMs - nowMs) / 1000) : 0;
  const displaySec = Math.ceil(remSec);
  return {
    mode: "countdown",
    remainingSeconds: displaySec,
    endAt: endAtMs,
    active: true,
    label: formatSleepRemaining(remSec),
  };
}

function publish(nowMs = Date.now()) {
  const next = computeSnapshot(nowMs);
  if (
    next.mode === snapshot.mode &&
    next.remainingSeconds === snapshot.remainingSeconds &&
    next.endAt === snapshot.endAt &&
    next.active === snapshot.active &&
    next.label === snapshot.label
  ) {
    return;
  }
  snapshot = next;
  for (const l of listeners) l();
}

function stopTicking() {
  if (tickTimer !== null) {
    clearTimeout(tickTimer);
    tickTimer = null;
  }
}

function scheduleNextTick() {
  stopTicking();
  if (mode !== "countdown" || endAtMs === null) return;
  const remSec = (endAtMs - Date.now()) / 1000;
  // Tick at 100ms during the final fade window for a smooth volume ramp, 1000ms otherwise.
  const delayMs = remSec <= FADE_DURATION_SEC + 1 ? 100 : 1000;
  tickTimer = setTimeout(handleTick, delayMs);
}

function handleTick() {
  tickTimer = null;
  if (mode !== "countdown" || endAtMs === null) {
    publish();
    return;
  }
  const nowMs = Date.now();
  if (nowMs >= endAtMs) {
    mode = "off";
    endAtMs = null;
    stopTicking();
    publish(nowMs);
    reportFadeFactor(0, true);
    callbacks.onPause?.();
    // Restore fade factor right after pause so the next playback session starts at full volume.
    reportFadeFactor(1, true);
    return;
  }

  reportFadeFactor(computeFadeFactor(nowMs));
  publish(nowMs);
  scheduleNextTick();
}

/** Registers player callbacks for pausing playback and applying the 10-second volume fade. */
export function configureSleepTimer(cb: SleepTimerCallbacks): void {
  callbacks = { ...callbacks, ...cb };
}

/** Starts a countdown sleep timer for `minutes` minutes. Non-positive values cancel the timer. */
export function startSleepTimer(minutes: number): void {
  if (!Number.isFinite(minutes) || minutes <= 0) {
    cancelSleepTimer();
    return;
  }
  const nowMs = Date.now();
  mode = "countdown";
  endAtMs = nowMs + minutes * 60_000;
  reportFadeFactor(computeFadeFactor(nowMs));
  publish(nowMs);
  scheduleNextTick();
}

/** Arms the sleep timer to pause playback when the currently playing track ends. */
export function startSleepEndOfTrack(): void {
  stopTicking();
  mode = "endOfTrack";
  endAtMs = null;
  reportFadeFactor(1);
  publish();
}

/** Extends an active countdown by `minutes` (default 5), or starts a fresh countdown if off / end-of-track. */
export function extendSleepTimer(minutes = 5): void {
  if (!Number.isFinite(minutes) || minutes <= 0) return;
  const nowMs = Date.now();
  if (mode === "countdown" && endAtMs !== null) {
    const base = Math.max(endAtMs, nowMs);
    endAtMs = base + minutes * 60_000;
    reportFadeFactor(computeFadeFactor(nowMs));
    publish(nowMs);
    scheduleNextTick();
  } else {
    startSleepTimer(minutes);
  }
}

/** Cancels any active sleep timer and restores playback fade factor to `1.0`. */
export function cancelSleepTimer(): void {
  stopTicking();
  mode = "off";
  endAtMs = null;
  reportFadeFactor(1);
  publish();
}

/**
 * Notify the sleep timer that the current track finished naturally.
 * If armed for `endOfTrack`, disarms the timer, invokes `onPause`, and returns `true`
 * so the player knows not to advance to the next track.
 */
export function onTrackEndedForSleepTimer(): boolean {
  if (mode !== "endOfTrack") return false;
  stopTicking();
  mode = "off";
  endAtMs = null;
  reportFadeFactor(1);
  publish();
  callbacks.onPause?.();
  return true;
}

/** Current sleep timer snapshot (for non-React callers). */
export function getSleepTimerSnapshot(): SleepTimerSnapshot {
  return snapshot;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** React hook returning live sleep timer state (`{ mode, remainingSeconds, endAt, active, label }`). */
export function useSleepTimer(): SleepTimerSnapshot {
  return useSyncExternalStore(subscribe, getSleepTimerSnapshot, getSleepTimerSnapshot);
}
