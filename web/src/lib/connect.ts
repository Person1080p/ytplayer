// Live Remote Handoff (Spotify Connect-style) client for the Web UI.
// Registers this browser player with `/api/connect/state`, streams live device updates &
// remote commands from `/api/connect/events`, and supports seamless playback handoff.

import { create } from "zustand";
import { randomId, type Track } from "./api";
import { loadTransferredTracks, next, pause, play, previous, seek } from "./player";
import { currentTrack, useStore } from "./store";
import { apiFetch, getConnection, getToken } from "./transport";

export type RemoteDeviceState = {
  deviceId: string;
  name: string;
  platform: string;
  isPlaying: boolean;
  track?: Track | null;
  position: number;
  duration: number;
  queueCount: number;
  updatedAt: number;
  isActive: boolean;
};

export type RemoteCommandKind =
  | "play"
  | "pause"
  | "next"
  | "previous"
  | "seek"
  | "transfer"
  | "requestTransfer";

export type RemoteCommand = {
  id: string;
  targetDeviceId: string;
  fromDeviceId?: string | null;
  command: RemoteCommandKind;
  position?: number | null;
  tracks?: Track[] | null;
  index?: number | null;
  autoPlay?: boolean | null;
  sentAt: number;
};

type ConnectEvent =
  | { type: "devices"; devices: RemoteDeviceState[] }
  | { type: "command"; command: RemoteCommand };

const DEVICE_ID_KEY = "ytp.connect.deviceId";
const DEVICE_NAME_KEY = "ytp.connect.deviceName";
const HEARTBEAT_MS = 10_000;

function readOrCreateDeviceId(): string {
  try {
    const existing = localStorage.getItem(DEVICE_ID_KEY);
    if (existing && existing.length >= 8) return existing;
    const id = `web_${randomId()}`;
    localStorage.setItem(DEVICE_ID_KEY, id);
    return id;
  } catch {
    return `web_${randomId()}`;
  }
}

function defaultBrowserName(): string {
  try {
    const saved = localStorage.getItem(DEVICE_NAME_KEY);
    if (saved && saved.trim()) return saved.trim();
  } catch {
    /* ignore */
  }
  const ua = typeof navigator !== "undefined" ? navigator.userAgent : "";
  const browser = /Edg\//.test(ua)
    ? "Edge"
    : /Firefox\//.test(ua)
      ? "Firefox"
      : /Chrome\//.test(ua) && !/Chromium/.test(ua)
        ? "Chrome"
        : /Safari\//.test(ua)
          ? "Safari"
          : "Web";
  const os = /Mac OS X|Macintosh/.test(ua)
    ? "Mac"
    : /Windows/.test(ua)
      ? "Windows"
      : /Linux/.test(ua)
        ? "Linux"
        : /iPhone|iPad/.test(ua)
          ? "iOS"
          : "";
  return os ? `${browser} on ${os}` : `YTP ${browser}`;
}

type ConnectStore = {
  deviceId: string;
  deviceName: string;
  devices: RemoteDeviceState[];
  connected: boolean;
  setDeviceName: (name: string) => void;
};

const initialDeviceId = readOrCreateDeviceId();
const initialDeviceName = defaultBrowserName();

export const useConnect = create<ConnectStore>((set) => ({
  deviceId: initialDeviceId,
  deviceName: initialDeviceName,
  devices: [],
  connected: false,
  setDeviceName: (name) => {
    const clean = name.trim() || defaultBrowserName();
    try {
      localStorage.setItem(DEVICE_NAME_KEY, clean);
    } catch {
      /* ignore */
    }
    set({ deviceName: clean });
    void pushConnectState();
  },
}));

let running = false;
let heartbeatTimer: ReturnType<typeof setInterval> | null = null;
let throttleTimer: ReturnType<typeof setTimeout> | null = null;
let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
let eventSource: EventSource | null = null;
let streamAbort: AbortController | null = null;
let unsubscribeStore: (() => void) | null = null;
const handledCommands = new Set<string>();

/** Send this browser player's current playback state to `/api/connect/state`. */
export async function pushConnectState(): Promise<RemoteDeviceState | null> {
  const { deviceId, deviceName } = useConnect.getState();
  const s = useStore.getState();
  const track = currentTrack(s);
  const tracks = s.queue ? s.queue.items.map((it) => it.track) : [];
  const index = s.queue?.index ?? 0;

  try {
    const res = await apiFetch("/connect/state", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        deviceId,
        name: deviceName,
        platform: "web",
        isPlaying: s.playing,
        track,
        position: s.position,
        duration: s.duration,
        queueCount: tracks.length,
        isActive: s.playing,
        tracks,
        index,
      }),
    });
    if (!res.ok) return null;
    return (await res.json()) as RemoteDeviceState;
  } catch {
    return null;
  }
}

/** Fetch all currently active devices from `/api/connect/devices`. */
export async function fetchConnectDevices(): Promise<RemoteDeviceState[]> {
  const res = await apiFetch("/connect/devices");
  if (!res.ok) return [];
  const list = (await res.json()) as RemoteDeviceState[];
  useConnect.setState({ devices: list });
  return list;
}

/** Send a live remote control or transfer command to another device. */
export async function sendConnectCommand(
  targetDeviceId: string,
  command: RemoteCommandKind,
  opts: { position?: number; tracks?: Track[]; index?: number; autoPlay?: boolean } = {},
): Promise<boolean> {
  const { deviceId } = useConnect.getState();
  try {
    const res = await apiFetch("/connect/command", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        targetDeviceId,
        fromDeviceId: deviceId,
        command,
        position: opts.position,
        tracks: opts.tracks,
        index: opts.index,
        autoPlay: opts.autoPlay,
      }),
    });
    return res.ok;
  } catch {
    return false;
  }
}

/** Hand off this browser's current queue & playback position to another connected device. */
export async function transferPlaybackTo(targetDeviceId: string): Promise<boolean> {
  const s = useStore.getState();
  const tracks = s.queue ? s.queue.items.map((it) => it.track) : [];
  const index = s.queue?.index ?? 0;
  const ok = await sendConnectCommand(targetDeviceId, "transfer", {
    tracks,
    index,
    position: s.position,
    autoPlay: true,
  });
  if (ok && s.playing) {
    pause();
    void pushConnectState();
  }
  return ok;
}

/** Ask another device to hand its playback over to this browser. */
export async function pullPlaybackFrom(sourceDeviceId: string): Promise<boolean> {
  return sendConnectCommand(sourceDeviceId, "requestTransfer");
}

/** Seek playback on another connected device to `position` seconds. */
export async function sendRemoteSeek(targetDeviceId: string, position: number): Promise<boolean> {
  return sendConnectCommand(targetDeviceId, "seek", { position });
}

/** Fallback poll for queued commands when SSE is disconnected. */
async function pollPendingCommands(): Promise<void> {
  const { deviceId } = useConnect.getState();
  try {
    const res = await apiFetch(`/connect/commands?deviceId=${encodeURIComponent(deviceId)}`);
    if (!res.ok) return;
    const cmds = (await res.json()) as RemoteCommand[];
    if (Array.isArray(cmds)) {
      for (const cmd of cmds) {
        if (cmd && typeof cmd.id === "string") handleCommand(cmd);
      }
    }
  } catch {
    /* ignore transient poll errors */
  }
}

function handleCommand(cmd: RemoteCommand) {
  const { deviceId } = useConnect.getState();
  if (cmd.targetDeviceId !== deviceId) return;
  if (handledCommands.has(cmd.id)) return;
  handledCommands.add(cmd.id);
  if (handledCommands.size > 64) {
    const first = handledCommands.values().next().value;
    if (first) handledCommands.delete(first);
  }

  switch (cmd.command) {
    case "play":
      play();
      break;
    case "pause":
      pause();
      break;
    case "next":
      next();
      break;
    case "previous":
      previous();
      break;
    case "seek":
      if (typeof cmd.position === "number" && isFinite(cmd.position)) {
        seek(cmd.position);
      }
      break;
    case "transfer":
      if (cmd.tracks && cmd.tracks.length > 0) {
        const idx = Math.max(0, Math.min(cmd.index ?? 0, cmd.tracks.length - 1));
        loadTransferredTracks(cmd.tracks, idx, {
          autoPlay: cmd.autoPlay !== false,
          position: typeof cmd.position === "number" && isFinite(cmd.position) && cmd.position > 1 ? cmd.position : undefined,
        });
        useStore.getState().toastMsg("Playback transferred here");
      }
      break;
    case "requestTransfer":
      if (cmd.fromDeviceId) {
        void transferPlaybackTo(cmd.fromDeviceId);
      }
      break;
  }
  scheduleStatePush();
}

function handleEventPayload(raw: string) {
  try {
    const ev = JSON.parse(raw) as ConnectEvent;
    if (ev.type === "devices" && Array.isArray(ev.devices)) {
      useConnect.setState({ devices: ev.devices, connected: true });
    } else if (ev.type === "command" && ev.command) {
      handleCommand(ev.command);
    }
  } catch {
    /* ignore malformed SSE lines */
  }
}

function scheduleReconnect() {
  if (!running || reconnectTimer) return;
  useConnect.setState({ connected: false });
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    if (running) openEventStream();
  }, 4000);
}

function openEventStream() {
  closeEventStream();
  const conn = getConnection();

  // Direct mode can use native EventSource; tailnet mode streams via apiFetch().
  if (conn?.mode !== "tailnet" && typeof EventSource !== "undefined") {
    const token = getToken();
    const url = token
      ? `/api/connect/events?token=${encodeURIComponent(token)}`
      : "/api/connect/events";
    const es = new EventSource(url);
    eventSource = es;
    es.onopen = () => useConnect.setState({ connected: true });
    es.onmessage = (msg) => handleEventPayload(msg.data);
    es.onerror = () => {
      es.close();
      if (eventSource === es) eventSource = null;
      scheduleReconnect();
    };
    return;
  }

  const ctrl = new AbortController();
  streamAbort = ctrl;
  void (async () => {
    try {
      const res = await apiFetch("/connect/events", {
        headers: { accept: "text/event-stream" },
        signal: ctrl.signal,
      });
      if (!res.ok || !res.body) {
        scheduleReconnect();
        return;
      }
      useConnect.setState({ connected: true });
      const reader = res.body.getReader();
      const dec = new TextDecoder();
      let buf = "";
      while (running && !ctrl.signal.aborted) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += dec.decode(value, { stream: true });
        let idx: number;
        while ((idx = buf.indexOf("\n\n")) !== -1) {
          const frame = buf.slice(0, idx);
          buf = buf.slice(idx + 2);
          for (const line of frame.split("\n")) {
            if (line.startsWith("data:")) {
              handleEventPayload(line.slice(5).trim());
            }
          }
        }
      }
    } catch {
      /* reconnect below */
    } finally {
      if (streamAbort === ctrl) streamAbort = null;
      if (running) scheduleReconnect();
    }
  })();
}

function closeEventStream() {
  if (eventSource) {
    eventSource.close();
    eventSource = null;
  }
  if (streamAbort) {
    streamAbort.abort();
    streamAbort = null;
  }
}

function scheduleStatePush() {
  if (throttleTimer) return;
  throttleTimer = setTimeout(() => {
    throttleTimer = null;
    if (running) void pushConnectState();
  }, 600);
}

/** Start registering this browser with `/api/connect/state` and listening on `/api/connect/events`. */
export function startConnect() {
  if (running) return;
  running = true;

  void pushConnectState();
  void fetchConnectDevices().catch(() => {});
  void pollPendingCommands();
  openEventStream();

  heartbeatTimer = setInterval(() => {
    if (!running) return;
    void pushConnectState();
    if (!useConnect.getState().connected) {
      void pollPendingCommands();
    }
  }, HEARTBEAT_MS);

  let prevPlaying = useStore.getState().playing;
  let prevTrackId = currentTrack(useStore.getState())?.videoId ?? null;
  unsubscribeStore = useStore.subscribe((state) => {
    const trackId = currentTrack(state)?.videoId ?? null;
    if (state.playing !== prevPlaying || trackId !== prevTrackId) {
      prevPlaying = state.playing;
      prevTrackId = trackId;
      scheduleStatePush();
    }
  });
}

/** Stop heartbeats and disconnect from `/api/connect/events`. */
export function stopConnect() {
  running = false;
  if (heartbeatTimer) {
    clearInterval(heartbeatTimer);
    heartbeatTimer = null;
  }
  if (throttleTimer) {
    clearTimeout(throttleTimer);
    throttleTimer = null;
  }
  if (reconnectTimer) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }
  if (unsubscribeStore) {
    unsubscribeStore();
    unsubscribeStore = null;
  }
  closeEventStream();
  useConnect.setState({ connected: false });
}
