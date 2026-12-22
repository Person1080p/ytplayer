import { useEffect, useMemo, useRef, useState } from "react";
import { useNavigate } from "react-router-dom";
import {
  api,
  fmtTime,
  SOURCE_LABELS,
  type ArtworkSearchResult,
  type AudioSource,
  type LyricsResponse,
  type Track,
  type TrackInfoResponse,
} from "../lib/api";
import {
  clearArtworkOverrideLocal,
  setArtworkOverrideLocal,
  useArtworkOverride,
} from "../lib/artworkOverrides";
import {
  EQ_LABELS,
  EQ_MAX_DB,
  EQ_MIN_DB,
  EQ_PRESETS,
  EQ_STEP_DB,
  resetAllEffects,
  resetEq,
  setEqBand,
  setEqEnabled,
  setEqPreset,
  setLoudnessNormalization,
  setMonoAudio,
  setPlaybackSpeed,
  setStereoBalance,
  SPEED_PRESETS,
  useAudioEffects,
} from "../lib/audioEffects";
import {
  fetchConnectDevices,
  pullPlaybackFrom,
  sendConnectCommand,
  sendRemoteSeek,
  transferPlaybackTo,
  useConnect,
  type RemoteDeviceState,
} from "../lib/connect";
import { setLiked, useLibrary } from "../lib/library";
import {
  LYRICS_CARD_THEME_MAP,
  LYRICS_CARD_THEMES,
  parseLRC,
  renderLyricsCardPNG,
  type LyricsCardThemeId,
} from "../lib/lyricsCard";
import { getOfflineItem, isDownloaded, useOfflineDownloads } from "../lib/offlineDownloads";
import { useYoutubeOn } from "../lib/serverStatus";
import { shareBlobFile } from "../lib/share";
import {
  cancelSleepTimer,
  extendSleepTimer,
  SLEEP_TIMER_PRESETS,
  startSleepEndOfTrack,
  startSleepTimer,
  useSleepTimer,
} from "../lib/sleepTimer";
import { currentTrack, useStore } from "../lib/store";
import { isTailnet } from "../lib/transport";
import {
  CheckIcon,
  CloseIcon,
  CopyIcon,
  DevicesIcon,
  HeartFilledIcon,
  HeartIcon,
  ImageIcon,
  MoonIcon,
  NextIcon,
  PauseIcon,
  PlayIcon,
  PrevIcon,
  RefreshIcon,
  SearchIcon,
  ShareIcon,
  SlidersIcon,
  UploadIcon,
} from "./Icons";
import { artistLink } from "./Shelf";
import { Cover, resolveArtUrl } from "./TrackRow";

/** Shared sheet modal shell matching `Sheets.tsx` conventions (Escape & backdrop close). */
function SheetFrame({ onClose, children }: { onClose: () => void; children: React.ReactNode }) {
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <div className="sheet" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-grip" />
        {children}
      </div>
    </div>
  );
}

function formatBytes(bytes?: number | null): string {
  if (bytes == null || !isFinite(bytes) || bytes <= 0) return "—";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

function formatSpeed(speed: number): string {
  return `${speed.toFixed(2).replace(/\.?0+$/, "")}×`;
}

function formatDb(db: number): string {
  if (Math.abs(db) < 0.05) return "0";
  const sign = db > 0 ? "+" : "";
  return `${sign}${db % 1 === 0 ? db.toFixed(0) : db.toFixed(1)}`;
}

async function copyPlainText(text: string): Promise<boolean> {
  if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      /* fallback below */
    }
  }
  try {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.top = "-9999px";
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

const sectionBoxStyle: React.CSSProperties = {
  background: "var(--bg-3)",
  border: "1px solid var(--line)",
  borderRadius: "var(--radius)",
  padding: "12px 14px",
  marginBottom: 12,
};

const sheetHeaderRowStyle: React.CSSProperties = {
  display: "flex",
  alignItems: "center",
  justifyContent: "space-between",
  gap: 8,
  padding: "2px 6px 10px",
  borderBottom: "1px solid var(--line)",
  marginBottom: 12,
};

// ============================================================================================
// 1. Audio Effects / EQ Sheet
// ============================================================================================

export function AudioEffectsSheet() {
  const open = useStore((s) => s.audioEffectsOpen);
  const close = useStore((s) => s.closeAudioEffects);
  const effects = useAudioEffects();
  if (!open) return null;

  const balanceLabel =
    Math.abs(effects.stereoBalance) < 0.02
      ? "Center"
      : effects.stereoBalance < 0
        ? `L ${Math.round(Math.abs(effects.stereoBalance) * 100)}%`
        : `R ${Math.round(effects.stereoBalance * 100)}%`;

  return (
    <SheetFrame onClose={close}>
      <div className="sheet-header-row" style={sheetHeaderRowStyle}>
        <div className="row gap" style={{ fontWeight: 700, fontSize: 17 }}>
          <SlidersIcon size={19} />
          <span>Audio Effects &amp; EQ</span>
        </div>
        <button className="icon-btn" onClick={close} aria-label="Close" style={{ width: 34, height: 34 }}>
          <CloseIcon size={18} />
        </button>
      </div>

      {/* 6-band Equalizer */}
      <div className="fx-section" style={sectionBoxStyle}>
        <div className="row between" style={{ marginBottom: 10 }}>
          <label className="switch" style={{ fontWeight: 600 }}>
            <input
              type="checkbox"
              checked={effects.eqEnabled}
              onChange={(e) => setEqEnabled(e.target.checked)}
            />
            <span>6-Band Equalizer</span>
          </label>
          <button className="btn small ghost" type="button" onClick={resetEq}>
            Reset EQ
          </button>
        </div>

        <div
          className="fx-presets"
          style={{ display: "flex", flexWrap: "wrap", gap: 6, marginBottom: 14 }}
        >
          {EQ_PRESETS.map((p) => {
            const active = effects.eqPreset === p.id;
            return (
              <button
                key={p.id}
                type="button"
                className={`btn small ${active ? "" : "ghost"}`}
                onClick={() => setEqPreset(p.id)}
                style={{
                  padding: "4px 10px",
                  fontSize: 12,
                  border: active ? "1px solid var(--accent)" : "1px solid var(--line)",
                }}
              >
                {p.label}
              </button>
            );
          })}
        </div>

        <div
          className="eq-bands"
          style={{
            display: "grid",
            gridTemplateColumns: "repeat(6, minmax(0, 1fr))",
            gap: 6,
            alignItems: "center",
            opacity: effects.eqEnabled ? 1 : 0.55,
            transition: "opacity 0.15s",
          }}
        >
          {EQ_LABELS.map((label, i) => {
            const val = effects.eqBands[i] ?? 0;
            return (
              <div
                key={label}
                className="eq-band"
                style={{
                  display: "flex",
                  flexDirection: "column",
                  alignItems: "center",
                  gap: 6,
                }}
              >
                <span
                  className="small muted"
                  title="Double-click to reset to 0 dB"
                  onDoubleClick={() => setEqBand(i, 0)}
                  style={{
                    fontSize: 11,
                    fontVariantNumeric: "tabular-nums",
                    color: Math.abs(val) >= 0.05 && effects.eqEnabled ? "var(--accent)" : "var(--muted)",
                    cursor: "pointer",
                    userSelect: "none",
                  }}
                >
                  {formatDb(val)}
                </span>
                <div
                  style={{
                    width: 32,
                    height: 128,
                    display: "flex",
                    alignItems: "center",
                    justifyContent: "center",
                    position: "relative",
                  }}
                >
                  <input
                    type="range"
                    aria-label={`${label} Hz gain`}
                    min={EQ_MIN_DB}
                    max={EQ_MAX_DB}
                    step={EQ_STEP_DB}
                    value={val}
                    onChange={(e) => setEqBand(i, Number(e.target.value))}
                    onDoubleClick={() => setEqBand(i, 0)}
                    title={`${label} Hz: ${formatDb(val)} dB (double-click to reset)`}
                    style={{
                      width: 118,
                      height: 24,
                      transform: "rotate(-90deg)",
                      accentColor: "var(--accent)",
                      cursor: "pointer",
                      margin: 0,
                    }}
                  />
                </div>
                <span className="small muted" style={{ fontSize: 11 }}>
                  {label}
                </span>
              </div>
            );
          })}
        </div>
        <div className="muted small" style={{ textAlign: "center", marginTop: 8, fontSize: 11 }}>
          Double-click any band to reset to 0 dB
        </div>
      </div>

      {/* Playback Speed */}
      <div className="fx-section" style={sectionBoxStyle}>
        <div className="row between" style={{ marginBottom: 8 }}>
          <span style={{ fontWeight: 600, fontSize: 14 }}>
            Playback Speed ·{" "}
            <span style={{ color: Math.abs(effects.playbackSpeed - 1) >= 0.01 ? "var(--accent)" : "var(--text)" }}>
              {formatSpeed(effects.playbackSpeed)}
            </span>
          </span>
          <button
            className="btn small ghost"
            type="button"
            disabled={Math.abs(effects.playbackSpeed - 1) < 0.01}
            onClick={() => setPlaybackSpeed(1.0)}
          >
            Reset (1.0×)
          </button>
        </div>
        <input
          type="range"
          min={0.5}
          max={2.0}
          step={0.05}
          value={effects.playbackSpeed}
          aria-label="Playback speed"
          onChange={(e) => setPlaybackSpeed(Number(e.target.value))}
          style={{ width: "100%", accentColor: "var(--accent)", marginBottom: 10 }}
        />
        <div style={{ display: "flex", flexWrap: "wrap", gap: 6 }}>
          {SPEED_PRESETS.map((sp) => {
            const active = Math.abs(effects.playbackSpeed - sp) < 0.01;
            return (
              <button
                key={sp}
                type="button"
                className={`btn small ${active ? "" : "ghost"}`}
                onClick={() => setPlaybackSpeed(sp)}
                style={{ padding: "4px 10px", fontSize: 12 }}
              >
                {formatSpeed(sp)}
              </button>
            );
          })}
        </div>
      </div>

      {/* Loudness Normalization */}
      <div className="fx-section" style={sectionBoxStyle}>
        <label className="switch" style={{ justifyContent: "space-between", width: "100%" }}>
          <div>
            <div style={{ fontWeight: 600, fontSize: 14 }}>Sound Check (Loudness Normalization)</div>
            <div className="muted small" style={{ fontSize: 12 }}>
              Targets -14 LUFS for consistent volume across tracks
            </div>
          </div>
          <input
            type="checkbox"
            checked={effects.loudnessNormalization}
            onChange={(e) => setLoudnessNormalization(e.target.checked)}
          />
        </label>
      </div>

      {/* Mono Audio & Stereo Balance */}
      <div className="fx-section" style={sectionBoxStyle}>
        <label className="switch" style={{ justifyContent: "space-between", width: "100%", marginBottom: 12 }}>
          <div>
            <div style={{ fontWeight: 600, fontSize: 14 }}>Mono Audio</div>
            <div className="muted small" style={{ fontSize: 12 }}>
              Combines left and right channels
            </div>
          </div>
          <input
            type="checkbox"
            checked={effects.monoAudio}
            onChange={(e) => setMonoAudio(e.target.checked)}
          />
        </label>

        <div className="row between" style={{ marginBottom: 6 }}>
          <span style={{ fontWeight: 600, fontSize: 14 }}>
            Stereo Balance · <span style={{ color: "var(--muted)" }}>{balanceLabel}</span>
          </span>
          <button
            className="btn small ghost"
            type="button"
            disabled={Math.abs(effects.stereoBalance) < 0.01}
            onClick={() => setStereoBalance(0)}
          >
            Center
          </button>
        </div>
        <div className="row gap" style={{ alignItems: "center" }}>
          <span className="small muted" style={{ width: 14, textAlign: "center" }}>
            L
          </span>
          <input
            type="range"
            min={-1}
            max={1}
            step={0.05}
            value={effects.stereoBalance}
            aria-label="Stereo L-R balance"
            onChange={(e) => setStereoBalance(Number(e.target.value))}
            onDoubleClick={() => setStereoBalance(0)}
            style={{ flex: 1, accentColor: "var(--accent)" }}
          />
          <span className="small muted" style={{ width: 14, textAlign: "center" }}>
            R
          </span>
        </div>
      </div>

      <div className="row between" style={{ padding: "4px 2px 0" }}>
        <button className="btn small ghost" type="button" onClick={resetAllEffects}>
          Reset all defaults
        </button>
        <button className="btn small" type="button" onClick={close}>
          Done
        </button>
      </div>
    </SheetFrame>
  );
}

// ============================================================================================
// 2. Sleep Timer Sheet
// ============================================================================================

export function SleepTimerSheet() {
  const open = useStore((s) => s.sleepTimerOpen);
  const close = useStore((s) => s.closeSleepTimer);
  const toast = useStore((s) => s.toastMsg);
  const sleep = useSleepTimer();
  if (!open) return null;

  return (
    <SheetFrame onClose={close}>
      <div className="sheet-header-row" style={sheetHeaderRowStyle}>
        <div className="row gap" style={{ fontWeight: 700, fontSize: 17 }}>
          <MoonIcon size={19} />
          <span>Sleep Timer</span>
        </div>
        <button className="icon-btn" onClick={close} aria-label="Close" style={{ width: 34, height: 34 }}>
          <CloseIcon size={18} />
        </button>
      </div>

      {sleep.active && (
        <div
          className="sleep-active-banner"
          style={{
            ...sectionBoxStyle,
            background: "color-mix(in srgb, var(--accent) 14%, var(--bg-3))",
            borderColor: "color-mix(in srgb, var(--accent) 45%, var(--line))",
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 10,
            flexWrap: "wrap",
          }}
        >
          <div>
            <div style={{ fontSize: 22, fontWeight: 700, fontVariantNumeric: "tabular-nums" }}>
              {sleep.label}
            </div>
            <div className="small muted">
              {sleep.mode === "endOfTrack"
                ? "Playback pauses after the current track"
                : "Volume fades smoothly over the final 10 seconds"}
            </div>
          </div>
          <div className="row gap">
            <button
              className="btn small ghost"
              type="button"
              onClick={() => {
                extendSleepTimer(5);
                toast("Extended sleep timer by 5 min");
              }}
            >
              +5 min
            </button>
            <button
              className="btn small ghost danger"
              type="button"
              onClick={() => {
                cancelSleepTimer();
                toast("Sleep timer cancelled");
              }}
            >
              Cancel
            </button>
          </div>
        </div>
      )}

      <div
        className="sleep-presets"
        style={{
          display: "grid",
          gridTemplateColumns: "repeat(auto-fill, minmax(110px, 1fr))",
          gap: 8,
          marginBottom: 12,
        }}
      >
        {SLEEP_TIMER_PRESETS.map((mins) => (
          <button
            key={mins}
            type="button"
            className="btn ghost"
            onClick={() => {
              startSleepTimer(mins);
              toast(`Sleep timer set for ${mins} min`);
              close();
            }}
            style={{
              padding: "11px 12px",
              borderRadius: 12,
              border: "1px solid var(--line)",
            }}
          >
            {mins} min
          </button>
        ))}
      </div>

      <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
        <button
          type="button"
          className="sheet-item"
          onClick={() => {
            startSleepEndOfTrack();
            toast("Playback will stop at end of current track");
            close();
          }}
          style={{
            justifyContent: "space-between",
            background: sleep.mode === "endOfTrack" ? "var(--bg-3)" : undefined,
            border: sleep.mode === "endOfTrack" ? "1px solid var(--accent)" : "1px solid var(--line)",
          }}
        >
          <span>End of current track</span>
          {sleep.mode === "endOfTrack" && <CheckIcon size={18} />}
        </button>

        <button
          type="button"
          className="sheet-item"
          disabled={!sleep.active}
          onClick={() => {
            cancelSleepTimer();
            toast("Sleep timer off");
            close();
          }}
          style={{
            justifyContent: "space-between",
            opacity: sleep.active ? 1 : 0.5,
            border: "1px solid var(--line)",
          }}
        >
          <span>Off</span>
          {!sleep.active && <CheckIcon size={18} />}
        </button>
      </div>
    </SheetFrame>
  );
}

// ============================================================================================
// 3. Connect Devices Sheet
// ============================================================================================

function RemoteDeviceCard({
  device,
  canHandOff,
  onToast,
}: {
  device: RemoteDeviceState;
  canHandOff: boolean;
  onToast: (msg: string) => void;
}) {
  const [seekDraft, setSeekDraft] = useState<number | null>(null);
  const shownPos = seekDraft ?? device.position ?? 0;
  const dur = device.duration || device.track?.duration || 0;

  const commitSeek = (val: number) => {
    setSeekDraft(null);
    void sendRemoteSeek(device.deviceId, val);
  };

  return (
    <div className="connect-device-card" style={sectionBoxStyle}>
      <div className="row between" style={{ marginBottom: 8 }}>
        <div style={{ minWidth: 0 }}>
          <div className="row gap" style={{ fontWeight: 600 }}>
            <span className={`dot ${device.isPlaying ? "ok" : "warn"}`} />
            <span className="ellipsis">{device.name}</span>
          </div>
          <div className="small muted" style={{ fontSize: 12 }}>
            {device.platform.toUpperCase()} · {device.isPlaying ? "Playing" : "Paused"}
            {device.queueCount > 0 ? ` · ${device.queueCount} in queue` : ""}
          </div>
        </div>
      </div>

      {device.track ? (
        <div className="row gap" style={{ marginBottom: 10 }}>
          <Cover src={device.track.thumbnail} size={44} videoId={device.track.videoId} />
          <div className="track-text">
            <div className="track-title">{device.track.title}</div>
            <div className="track-sub">{device.track.artist}</div>
          </div>
        </div>
      ) : (
        <p className="muted small" style={{ margin: "0 0 10px" }}>
          Nothing playing on this device
        </p>
      )}

      {dur > 0 && (
        <div style={{ marginBottom: 10 }}>
          <input
            type="range"
            min={0}
            max={dur}
            step={1}
            value={Math.min(dur, Math.max(0, shownPos))}
            aria-label={`Seek on ${device.name}`}
            onChange={(e) => setSeekDraft(Number(e.target.value))}
            onMouseUp={(e) => commitSeek(Number((e.target as HTMLInputElement).value))}
            onTouchEnd={(e) => commitSeek(Number((e.target as HTMLInputElement).value))}
            onKeyUp={(e) => commitSeek(Number((e.target as HTMLInputElement).value))}
            style={{ width: "100%", accentColor: "var(--accent)" }}
          />
          <div className="row between small muted" style={{ fontSize: 11, fontVariantNumeric: "tabular-nums" }}>
            <span>{fmtTime(shownPos)}</span>
            <span>{fmtTime(dur)}</span>
          </div>
        </div>
      )}

      <div className="row between wrap" style={{ gap: 8 }}>
        <div className="row" style={{ gap: 4 }}>
          <button
            type="button"
            className="icon-btn"
            aria-label={`Previous on ${device.name}`}
            onClick={() => void sendConnectCommand(device.deviceId, "previous")}
            style={{ width: 34, height: 34, background: "var(--bg-2)" }}
          >
            <PrevIcon size={16} />
          </button>
          <button
            type="button"
            className="icon-btn"
            aria-label={device.isPlaying ? `Pause ${device.name}` : `Play ${device.name}`}
            onClick={() => void sendConnectCommand(device.deviceId, device.isPlaying ? "pause" : "play")}
            style={{ width: 36, height: 36, background: "var(--text)", color: "var(--bg)" }}
          >
            {device.isPlaying ? <PauseIcon size={16} /> : <PlayIcon size={16} />}
          </button>
          <button
            type="button"
            className="icon-btn"
            aria-label={`Next on ${device.name}`}
            onClick={() => void sendConnectCommand(device.deviceId, "next")}
            style={{ width: 34, height: 34, background: "var(--bg-2)" }}
          >
            <NextIcon size={16} />
          </button>
        </div>

        <div className="row gap">
          <button
            type="button"
            className="btn small ghost"
            onClick={async () => {
              const ok = await pullPlaybackFrom(device.deviceId);
              onToast(ok ? `Requesting playback from ${device.name}…` : "Couldn't reach device");
            }}
          >
            Transfer Here
          </button>
          <button
            type="button"
            className="btn small"
            disabled={!canHandOff}
            onClick={async () => {
              const ok = await transferPlaybackTo(device.deviceId);
              onToast(ok ? `Handed off playback to ${device.name}` : "Hand-off failed");
            }}
          >
            Hand Off
          </button>
        </div>
      </div>
    </div>
  );
}

export function ConnectDevicesSheet() {
  const open = useStore((s) => s.connectOpen);
  const close = useStore((s) => s.closeConnect);
  const toast = useStore((s) => s.toastMsg);
  const localTrack = useStore(currentTrack);
  const localPlaying = useStore((s) => s.playing);
  const hasQueue = useStore((s) => (s.queue?.items.length ?? 0) > 0);
  const { deviceId, deviceName, devices, connected, setDeviceName } = useConnect();
  const [nameDraft, setNameDraft] = useState(deviceName);

  useEffect(() => {
    setNameDraft(deviceName);
  }, [deviceName]);

  useEffect(() => {
    if (open) {
      void fetchConnectDevices().catch(() => {});
    }
  }, [open]);

  if (!open) return null;

  const others = devices.filter((d) => d.deviceId !== deviceId);

  const saveName = () => {
    const trimmed = nameDraft.trim();
    if (trimmed && trimmed !== deviceName) {
      setDeviceName(trimmed);
      toast(`Device renamed to “${trimmed}”`);
    }
  };

  return (
    <SheetFrame onClose={close}>
      <div className="sheet-header-row" style={sheetHeaderRowStyle}>
        <div className="row gap" style={{ fontWeight: 700, fontSize: 17 }}>
          <DevicesIcon size={19} />
          <span>Connect Devices</span>
        </div>
        <div className="row" style={{ gap: 4 }}>
          <button
            type="button"
            className="icon-btn"
            aria-label="Refresh devices"
            onClick={() => void fetchConnectDevices().catch(() => {})}
            style={{ width: 34, height: 34 }}
          >
            <RefreshIcon size={16} />
          </button>
          <button type="button" className="icon-btn" onClick={close} aria-label="Close" style={{ width: 34, height: 34 }}>
            <CloseIcon size={18} />
          </button>
        </div>
      </div>

      {/* This device */}
      <div className="connect-self-card" style={sectionBoxStyle}>
        <div className="row between" style={{ marginBottom: 8 }}>
          <span className="small muted" style={{ fontWeight: 600, textTransform: "uppercase", letterSpacing: "0.05em" }}>
            This device
          </span>
          <span className={`pill ${connected ? "on" : ""}`}>{connected ? "Live" : "Reconnecting"}</span>
        </div>
        <form
          className="row gap"
          onSubmit={(e) => {
            e.preventDefault();
            saveName();
          }}
        >
          <input
            className="input grow"
            value={nameDraft}
            onChange={(e) => setNameDraft(e.target.value)}
            onBlur={saveName}
            aria-label="This device name"
            placeholder="Device name"
          />
          <button className="btn small ghost" type="submit" disabled={!nameDraft.trim() || nameDraft.trim() === deviceName}>
            Save
          </button>
        </form>
        <div className="small muted" style={{ marginTop: 8 }}>
          {localTrack
            ? `${localPlaying ? "Playing" : "Paused"}: ${localTrack.title} — ${localTrack.artist}`
            : "Idle — nothing playing"}
        </div>
      </div>

      {/* Other online devices */}
      <div className="small muted" style={{ fontWeight: 600, margin: "4px 6px 8px", textTransform: "uppercase", letterSpacing: "0.05em" }}>
        Other devices ({others.length})
      </div>
      {others.length === 0 ? (
        <div style={{ ...sectionBoxStyle, textAlign: "center", color: "var(--muted)", padding: "20px 14px" }}>
          No other YTP Music devices are online right now. Open YTP Music on your phone or another browser to control or hand off playback.
        </div>
      ) : (
        others.map((d) => (
          <RemoteDeviceCard key={d.deviceId} device={d} canHandOff={hasQueue} onToast={toast} />
        ))
      )}
    </SheetFrame>
  );
}

// ============================================================================================
// 4. Lyrics Share Card Sheet
// ============================================================================================

export function LyricsShareSheet() {
  const track = useStore((s) => s.lyricsShareOf);
  const close = useStore((s) => s.closeLyricsShare);
  const toast = useStore((s) => s.toastMsg);
  const override = useArtworkOverride(track?.videoId);

  const [loading, setLoading] = useState(false);
  const [lyricsData, setLyricsData] = useState<LyricsResponse | null>(null);
  const [selectedIdx, setSelectedIdx] = useState<number[]>([]);
  const [useCustom, setUseCustom] = useState(false);
  const [customText, setCustomText] = useState("");
  const [themeId, setThemeId] = useState<LyricsCardThemeId>("midnightCrimson");
  const [rendering, setRendering] = useState(false);

  useEffect(() => {
    if (!track) return;
    let alive = true;
    setLoading(true);
    setLyricsData(null);
    setSelectedIdx([]);
    setUseCustom(false);
    setCustomText("");
    api
      .lyrics(track.videoId, {
        title: track.title,
        artist: track.artist,
        album: track.album ?? undefined,
        duration: track.duration ?? undefined,
      })
      .then((res) => {
        if (!alive) return;
        setLyricsData(res);
      })
      .catch(() => {
        if (alive) setLyricsData({ source: "", synced: null, plain: null });
      })
      .finally(() => {
        if (alive) setLoading(false);
      });
    return () => {
      alive = false;
    };
  }, [track]);

  const allLines = useMemo(() => {
    if (!lyricsData) return [];
    if (lyricsData.synced) {
      const parsed = parseLRC(lyricsData.synced)
        .map((l) => l.text.trim())
        .filter(Boolean);
      if (parsed.length > 0) return parsed;
    }
    if (lyricsData.plain) {
      return lyricsData.plain
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter(Boolean);
    }
    return [];
  }, [lyricsData]);

  // Preselect first 2 lines once loaded if lyrics are available; otherwise open custom input.
  useEffect(() => {
    if (loading || !lyricsData) return;
    if (allLines.length > 0) {
      setSelectedIdx(allLines.slice(0, Math.min(2, allLines.length)).map((_, i) => i));
      setUseCustom(false);
    } else {
      setUseCustom(true);
    }
  }, [loading, lyricsData, allLines]);

  if (!track) return null;

  const chosenLines = useCustom
    ? customText
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter(Boolean)
        .slice(0, 4)
    : [...selectedIdx]
        .sort((a, b) => a - b)
        .map((i) => allLines[i])
        .filter(Boolean);

  const theme = LYRICS_CARD_THEME_MAP[themeId] ?? LYRICS_CARD_THEMES[0];
  const resolvedCover = resolveArtUrl(track.thumbnail, override) ?? undefined;
  // Ensure external HTTP(S) images are proxied same-origin for clean canvas export when not on tailnet.
  const canvasCoverUrl =
    resolvedCover && /^https?:\/\//i.test(resolvedCover) && !isTailnet()
      ? `/api/art?u=${encodeURIComponent(resolvedCover)}`
      : resolvedCover;

  const toggleLine = (i: number) => {
    setSelectedIdx((prev) => {
      if (prev.includes(i)) return prev.filter((x) => x !== i);
      if (prev.length >= 4) {
        toast("Select up to 4 lines");
        return prev;
      }
      return [...prev, i].sort((a, b) => a - b);
    });
  };

  const exportCard = async () => {
    const lines = chosenLines.length > 0 ? chosenLines : [track.title];
    setRendering(true);
    try {
      const blob = await renderLyricsCardPNG({
        lines,
        title: track.title,
        artist: track.artist,
        album: track.album ?? undefined,
        coverUrl: canvasCoverUrl,
        theme: themeId,
      });
      const safeName = `${track.artist}-${track.title}`.replace(/[^a-z0-9-_]+/gi, "_").slice(0, 60);
      const res = await shareBlobFile(blob, `${safeName || "lyrics-card"}.png`, `${track.title} — ${track.artist}`);
      toast(res === "shared" ? "Shared lyrics card" : "Downloaded lyrics card PNG");
    } catch (e) {
      toast(`Couldn't create lyrics card: ${(e as Error).message}`);
    } finally {
      setRendering(false);
    }
  };

  return (
    <SheetFrame onClose={close}>
      <div className="sheet-header-row" style={sheetHeaderRowStyle}>
        <div className="row gap" style={{ fontWeight: 700, fontSize: 17 }}>
          <ShareIcon size={18} />
          <span>Share Lyrics Card</span>
        </div>
        <button type="button" className="icon-btn" onClick={close} aria-label="Close" style={{ width: 34, height: 34 }}>
          <CloseIcon size={18} />
        </button>
      </div>

      {/* Live Preview Card */}
      <div
        className="lyrics-card-preview"
        style={{
          borderRadius: 16,
          padding: "18px 18px 16px",
          marginBottom: 14,
          background: `linear-gradient(135deg, ${theme.swatchColors[0]}, ${theme.swatchColors[1]})`,
          color: theme.primaryText,
          border: "1px solid rgba(255,255,255,0.12)",
          boxShadow: "0 12px 32px rgba(0,0,0,0.35)",
        }}
      >
        <div className="row gap" style={{ marginBottom: 14 }}>
          <Cover src={track.thumbnail} size={46} videoId={track.videoId} />
          <div style={{ minWidth: 0, flex: 1 }}>
            <div style={{ fontWeight: 700, fontSize: 15, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
              {track.title}
            </div>
            <div style={{ fontSize: 13, color: theme.secondaryText, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
              {track.artist}
            </div>
          </div>
        </div>

        <div
          style={{
            fontFamily: theme.id === "vinylCream" ? 'Georgia, "Times New Roman", serif' : "inherit",
            fontWeight: 700,
            fontSize: chosenLines.length <= 2 ? 19 : 16,
            lineHeight: 1.35,
            minHeight: 68,
            marginBottom: 14,
          }}
        >
          <div style={{ color: theme.accentColor, fontSize: 28, lineHeight: 0.7, marginBottom: 6 }}>“</div>
          {(chosenLines.length > 0 ? chosenLines : ["Select up to 4 lyric lines below…"]).map((line, i) => (
            <div key={i} style={{ marginBottom: 4, opacity: chosenLines.length > 0 ? 1 : 0.6 }}>
              {line}
            </div>
          ))}
        </div>

        <div className="row between" style={{ fontSize: 11, color: theme.secondaryText }}>
          <span style={{ fontWeight: 700, color: theme.primaryText, opacity: 0.9 }}>YTP Music</span>
          {track.album && <span className="ellipsis">{track.album}</span>}
        </div>
      </div>

      {/* Theme Picker */}
      <div style={{ marginBottom: 12 }}>
        <div className="small muted" style={{ fontWeight: 600, marginBottom: 6 }}>
          Card Theme
        </div>
        <div style={{ display: "flex", gap: 8, overflowX: "auto", paddingBottom: 4 }}>
          {LYRICS_CARD_THEMES.map((t) => {
            const active = t.id === themeId;
            return (
              <button
                key={t.id}
                type="button"
                onClick={() => setThemeId(t.id)}
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  padding: "6px 10px",
                  borderRadius: 999,
                  background: "var(--bg-3)",
                  border: active ? "1.5px solid var(--accent)" : "1px solid var(--line)",
                  whiteSpace: "nowrap",
                  fontSize: 12,
                  fontWeight: active ? 600 : 400,
                }}
              >
                <span
                  style={{
                    width: 14,
                    height: 14,
                    borderRadius: "50%",
                    background: `linear-gradient(135deg, ${t.swatchColors[0]}, ${t.swatchColors[1]})`,
                    border: "1px solid rgba(255,255,255,0.25)",
                    flexShrink: 0,
                  }}
                />
                <span>{t.title}</span>
              </button>
            );
          })}
        </div>
      </div>

      {/* Line Selection or Custom Text */}
      <div className="row between" style={{ marginBottom: 6 }}>
        <span className="small muted" style={{ fontWeight: 600 }}>
          {useCustom ? "Custom lines (up to 4)" : `Select lines (${selectedIdx.length}/4)`}
        </span>
        <div className="row gap">
          {!useCustom && selectedIdx.length > 0 && (
            <button type="button" className="link-btn small muted" onClick={() => setSelectedIdx([])}>
              Clear
            </button>
          )}
          {allLines.length > 0 && (
            <button type="button" className="link-btn small" style={{ color: "var(--accent)" }} onClick={() => setUseCustom((v) => !v)}>
              {useCustom ? "Pick from lyrics" : "Custom text"}
            </button>
          )}
        </div>
      </div>

      {loading ? (
        <div className="spinner" style={{ margin: "20px auto" }} />
      ) : useCustom ? (
        <textarea
          className="input"
          rows={4}
          placeholder="Type up to 4 lyric lines (one per line)…"
          value={customText}
          onChange={(e) => setCustomText(e.target.value)}
          style={{ fontFamily: "inherit", fontSize: 14, marginTop: 4 }}
        />
      ) : (
        <div
          className="lyrics-share-lines"
          style={{
            maxHeight: 200,
            overflowY: "auto",
            display: "flex",
            flexDirection: "column",
            gap: 4,
            padding: 6,
            borderRadius: 12,
            background: "var(--bg)",
            border: "1px solid var(--line)",
            marginBottom: 12,
          }}
        >
          {allLines.map((line, i) => {
            const on = selectedIdx.includes(i);
            return (
              <button
                key={i}
                type="button"
                onClick={() => toggleLine(i)}
                style={{
                  textAlign: "left",
                  padding: "7px 10px",
                  borderRadius: 8,
                  fontSize: 13,
                  background: on ? "color-mix(in srgb, var(--accent) 22%, var(--bg-3))" : "transparent",
                  border: on ? "1px solid var(--accent)" : "1px solid transparent",
                  color: on ? "var(--text)" : "var(--muted)",
                  fontWeight: on ? 600 : 400,
                }}
              >
                {line}
              </button>
            );
          })}
        </div>
      )}

      <button
        type="button"
        className="btn"
        disabled={rendering || chosenLines.length === 0}
        onClick={exportCard}
        style={{ width: "100%", marginTop: 8 }}
      >
        <ShareIcon size={16} /> {rendering ? "Rendering PNG…" : "Share / Download PNG"}
      </button>
    </SheetFrame>
  );
}

// ============================================================================================
// 5. Track Info & Credits Sheet
// ============================================================================================

export function TrackInfoSheet() {
  const track = useStore((s) => s.trackInfoOf);
  const close = useStore((s) => s.closeTrackInfo);
  const toast = useStore((s) => s.toastMsg);
  const nav = useNavigate();
  const youtube = useYoutubeOn();
  const inLibrary = useLibrary((s) => (track ? s.ids.has(track.videoId) : false));
  useOfflineDownloads();

  const [info, setInfo] = useState<TrackInfoResponse | null>(null);
  const [loading, setLoading] = useState(false);
  const [heartBusy, setHeartBusy] = useState(false);

  useEffect(() => {
    if (!track) return;
    let alive = true;
    setLoading(true);
    setInfo(null);
    api
      .trackInfo(track.videoId)
      .then((res) => alive && setInfo(res))
      .catch(() => {})
      .finally(() => alive && setLoading(false));
    return () => {
      alive = false;
    };
  }, [track]);

  if (!track) return null;

  const t = info?.track ?? track;
  const offlineItem = getOfflineItem(track.videoId);
  const offlineSaved = isDownloaded(track.videoId);
  const srcKey = (info?.source ?? "") as AudioSource;
  const sourceLabel = srcKey in SOURCE_LABELS ? SOURCE_LABELS[srcKey] : info?.source || "—";

  const copyMetadata = async () => {
    const lines = [
      `Title: ${t.title}`,
      `Artist: ${t.artist}`,
      t.album ? `Album: ${t.album}` : null,
      `Duration: ${fmtTime(t.duration)}`,
      `Track ID: ${t.videoId}`,
      info?.source ? `Source: ${sourceLabel}` : null,
      info?.codec ? `Codec: ${info.codec}` : null,
      info?.bitrateKbps ? `Bitrate: ${info.bitrateKbps} kbps` : null,
      info?.loudnessDb != null ? `Loudness: ${info.loudnessDb.toFixed(1)} dB` : null,
      info?.fileSizeBytes ? `File size: ${formatBytes(info.fileSizeBytes)}` : null,
      info ? `Plays: ${info.playCount}` : null,
    ].filter(Boolean);
    const ok = await copyPlainText(lines.join("\n"));
    toast(ok ? "Copied track metadata" : "Couldn't copy metadata");
  };

  const rowStyle: React.CSSProperties = {
    display: "flex",
    justifyContent: "space-between",
    alignItems: "center",
    gap: 12,
    padding: "7px 0",
    borderBottom: "1px solid var(--line)",
    fontSize: 13,
  };

  return (
    <SheetFrame onClose={close}>
      <div className="sheet-head" style={{ justifyContent: "space-between" }}>
        <div className="row gap" style={{ minWidth: 0, flex: 1 }}>
          <Cover src={t.thumbnail} size={64} videoId={t.videoId} />
          <div className="track-text">
            <div className="track-title" style={{ fontSize: 16, fontWeight: 700 }}>
              {t.title}
            </div>
            <div className="track-sub">{t.artist}</div>
            {t.album && (
              <div className="track-sub" style={{ fontSize: 12 }}>
                {t.album}
              </div>
            )}
          </div>
        </div>
        <button
          type="button"
          className={`icon-btn heart ${inLibrary ? "on" : ""}`}
          aria-label={inLibrary ? "Remove from library" : "Add to library"}
          disabled={heartBusy}
          onClick={async () => {
            setHeartBusy(true);
            await setLiked(t, !inLibrary);
            setHeartBusy(false);
          }}
        >
          {inLibrary ? <HeartFilledIcon size={22} /> : <HeartIcon size={22} />}
        </button>
      </div>

      {/* Metadata */}
      <div style={sectionBoxStyle}>
        <div className="small muted" style={{ fontWeight: 700, marginBottom: 4, textTransform: "uppercase", letterSpacing: "0.05em" }}>
          Song Details
        </div>
        <div style={rowStyle}>
          <span className="muted">Title</span>
          <span style={{ textAlign: "right", fontWeight: 500 }}>{t.title}</span>
        </div>
        <div style={rowStyle}>
          <span className="muted">Artist</span>
          <div className="row gap" style={{ justifyContent: "flex-end", flexWrap: "wrap" }}>
            <span>{t.artist}</span>
            {youtube && (
              <button
                type="button"
                className="btn small ghost"
                style={{ padding: "3px 9px", fontSize: 12 }}
                onClick={() => {
                  close();
                  useStore.getState().setNowPlaying(false);
                  nav(artistLink(t.artist));
                }}
              >
                Go to artist
              </button>
            )}
          </div>
        </div>
        <div style={rowStyle}>
          <span className="muted">Album</span>
          <div className="row gap" style={{ justifyContent: "flex-end", flexWrap: "wrap" }}>
            <span>{t.album || "—"}</span>
            {t.album && (
              <button
                type="button"
                className="btn small ghost"
                style={{ padding: "3px 9px", fontSize: 12 }}
                onClick={() => {
                  close();
                  useStore.getState().setNowPlaying(false);
                  nav(`/search?q=${encodeURIComponent(`${t.album} ${t.artist}`)}&tab=albums`);
                }}
              >
                Go to album
              </button>
            )}
          </div>
        </div>
        <div style={rowStyle}>
          <span className="muted">Duration</span>
          <span style={{ fontVariantNumeric: "tabular-nums" }}>{fmtTime(t.duration)}</span>
        </div>
        <div style={{ ...rowStyle, borderBottom: 0 }}>
          <span className="muted">Track ID</span>
          <code>{t.videoId}</code>
        </div>
      </div>

      {/* Audio details */}
      <div style={sectionBoxStyle}>
        <div className="small muted" style={{ fontWeight: 700, marginBottom: 4, textTransform: "uppercase", letterSpacing: "0.05em" }}>
          Audio Details
        </div>
        {loading && !info ? (
          <div className="spinner" style={{ margin: "14px auto" }} />
        ) : (
          <>
            <div style={rowStyle}>
              <span className="muted">Source</span>
              <span>{sourceLabel}</span>
            </div>
            <div style={rowStyle}>
              <span className="muted">Codec</span>
              <span>{info?.codec || "—"}</span>
            </div>
            <div style={rowStyle}>
              <span className="muted">Bitrate</span>
              <span>{info?.bitrateKbps ? `${info.bitrateKbps} kbps` : "—"}</span>
            </div>
            <div style={rowStyle}>
              <span className="muted">Loudness</span>
              <span>{info?.loudnessDb != null ? `${info.loudnessDb.toFixed(1)} dB` : "—"}</span>
            </div>
            <div style={rowStyle}>
              <span className="muted">File size</span>
              <span>{formatBytes(offlineItem?.bytes ?? info?.fileSizeBytes)}</span>
            </div>
            <div style={{ ...rowStyle, borderBottom: 0 }}>
              <span className="muted">Cached / Offline</span>
              <span>
                {offlineSaved
                  ? `Offline on device${offlineItem ? ` (${formatBytes(offlineItem.bytes)})` : ""}`
                  : info?.cached
                    ? "Server cached"
                    : "Streamed"}
              </span>
            </div>
          </>
        )}
      </div>

      {/* Listening stats */}
      <div style={sectionBoxStyle}>
        <div className="small muted" style={{ fontWeight: 700, marginBottom: 4, textTransform: "uppercase", letterSpacing: "0.05em" }}>
          Listening Stats
        </div>
        <div style={rowStyle}>
          <span className="muted">Play count</span>
          <span style={{ fontVariantNumeric: "tabular-nums" }}>{info?.playCount ?? 0}</span>
        </div>
        <div style={{ ...rowStyle, borderBottom: 0 }}>
          <span className="muted">Last played</span>
          <span>
            {info?.lastPlayed
              ? new Date(info.lastPlayed * 1000).toLocaleString([], {
                  year: "numeric",
                  month: "short",
                  day: "numeric",
                  hour: "2-digit",
                  minute: "2-digit",
                })
              : "Never"}
          </span>
        </div>
      </div>

      <div className="row between" style={{ gap: 8 }}>
        <button type="button" className="btn small ghost" onClick={copyMetadata}>
          <CopyIcon size={15} /> Copy metadata
        </button>
        <button type="button" className="btn small" onClick={close}>
          Done
        </button>
      </div>
    </SheetFrame>
  );
}

// ============================================================================================
// 6. Artwork Picker Sheet
// ============================================================================================

async function resizeImageToJpegDataUrl(file: File, maxDim = 1200): Promise<string> {
  const objectUrl = URL.createObjectURL(file);
  try {
    const img = await new Promise<HTMLImageElement>((resolve, reject) => {
      const el = new Image();
      el.onload = () => resolve(el);
      el.onerror = () => reject(new Error("Couldn't read image file"));
      el.src = objectUrl;
    });
    const w = img.naturalWidth || img.width;
    const h = img.naturalHeight || img.height;
    const scale = Math.min(1, maxDim / Math.max(w, h, 1));
    const targetW = Math.max(1, Math.round(w * scale));
    const targetH = Math.max(1, Math.round(h * scale));
    const canvas = document.createElement("canvas");
    canvas.width = targetW;
    canvas.height = targetH;
    const ctx = canvas.getContext("2d");
    if (!ctx) throw new Error("Canvas 2D unavailable");
    ctx.drawImage(img, 0, 0, targetW, targetH);
    return canvas.toDataURL("image/jpeg", 0.88);
  } finally {
    URL.revokeObjectURL(objectUrl);
  }
}

export function ArtworkPickerSheet() {
  const track = useStore((s) => s.artworkPickerOf);
  const close = useStore((s) => s.closeArtworkPicker);
  const toast = useStore((s) => s.toastMsg);
  const override = useArtworkOverride(track?.videoId);

  const [query, setQuery] = useState("");
  const [results, setResults] = useState<ArtworkSearchResult[] | null>(null);
  const [searching, setSearching] = useState(false);
  const [urlInput, setUrlInput] = useState("");
  const [busy, setBusy] = useState(false);
  const fileRef = useRef<HTMLInputElement>(null);

  const runSearch = async (q: string, t: Track) => {
    const trimmed = q.trim();
    if (!trimmed) return;
    setSearching(true);
    try {
      const res = await api.searchArtwork({
        q: trimmed,
        artist: t.artist,
        album: t.album ?? undefined,
      });
      setResults(res.results ?? []);
    } catch (e) {
      toast((e as Error).message);
      setResults([]);
    } finally {
      setSearching(false);
    }
  };

  useEffect(() => {
    if (!track) return;
    const firstArtist = track.artist.split(/,| & | feat\. | ft\. /i)[0].trim();
    const initial = `${firstArtist} ${track.album || track.title}`.trim();
    setQuery(initial);
    setUrlInput("");
    setResults(null);
    void runSearch(initial, track);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [track?.videoId]);

  if (!track) return null;

  const statusBadge =
    override?.mode === "custom"
      ? `Manual · ${override.source || "Custom"}`
      : override?.mode === "original"
        ? "Original thumbnail"
        : "Automatic";

  const applyCustom = async (url: string, source: string) => {
    setBusy(true);
    try {
      const res = await api.setArtworkOverride(track.videoId, { mode: "custom", url, source });
      setArtworkOverrideLocal(track.videoId, res.override ?? { mode: "custom", url, source, updatedAt: Date.now() });
      toast(`Artwork updated (${source})`);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const applyOriginal = async () => {
    setBusy(true);
    try {
      const res = await api.setArtworkOverride(track.videoId, { mode: "original" });
      setArtworkOverrideLocal(track.videoId, res.override ?? { mode: "original", updatedAt: Date.now() });
      toast("Using original thumbnail");
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const resetAuto = async () => {
    setBusy(true);
    try {
      await api.deleteArtworkOverride(track.videoId);
      clearArtworkOverrideLocal(track.videoId);
      toast("Reset artwork to automatic");
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const onFilePick = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    e.target.value = "";
    if (!file) return;
    setBusy(true);
    try {
      const dataUrl = await resizeImageToJpegDataUrl(file, 1200);
      await applyCustom(dataUrl, "Upload");
    } catch (err) {
      toast((err as Error).message);
      setBusy(false);
    }
  };

  const previewUrl = (raw: string) => {
    if (raw.startsWith("data:") || raw.startsWith("/")) return raw;
    if (/^https?:\/\//i.test(raw) && !isTailnet()) return `/api/art?u=${encodeURIComponent(raw)}`;
    return raw;
  };

  return (
    <SheetFrame onClose={close}>
      <div className="sheet-header-row" style={sheetHeaderRowStyle}>
        <div className="row gap" style={{ fontWeight: 700, fontSize: 17 }}>
          <ImageIcon size={19} />
          <span>Change Artwork</span>
        </div>
        <button type="button" className="icon-btn" onClick={close} aria-label="Close" style={{ width: 34, height: 34 }}>
          <CloseIcon size={18} />
        </button>
      </div>

      {/* Current artwork & status */}
      <div className="row gap" style={{ ...sectionBoxStyle, alignItems: "center" }}>
        <Cover src={track.thumbnail} size={76} videoId={track.videoId} />
        <div style={{ minWidth: 0, flex: 1 }}>
          <div className="track-title" style={{ fontWeight: 600 }}>
            {track.title}
          </div>
          <div className="track-sub" style={{ marginBottom: 6 }}>
            {track.artist}
          </div>
          <span className={`pill ${override ? "on" : ""}`}>{statusBadge}</span>
        </div>
      </div>

      {/* Quick actions: Upload / Original / Automatic */}
      <div className="row gap wrap" style={{ marginBottom: 10 }}>
        <input ref={fileRef} type="file" accept="image/*" style={{ display: "none" }} onChange={onFilePick} />
        <button type="button" className="btn small ghost" disabled={busy} onClick={() => fileRef.current?.click()}>
          <UploadIcon size={14} /> Upload image
        </button>
        <button type="button" className="btn small ghost" disabled={busy} onClick={applyOriginal}>
          Use original thumbnail
        </button>
        <button type="button" className="btn small ghost" disabled={busy || !override} onClick={resetAuto}>
          Reset to automatic
        </button>
      </div>

      {/* Paste image URL */}
      <form
        className="row gap"
        style={{ marginBottom: 12 }}
        onSubmit={(e) => {
          e.preventDefault();
          const trimmed = urlInput.trim();
          if (trimmed) void applyCustom(trimmed, "URL");
        }}
      >
        <input
          className="input grow"
          value={urlInput}
          onChange={(e) => setUrlInput(e.target.value)}
          placeholder="Paste image URL (https://…)"
          aria-label="Paste image URL"
        />
        <button className="btn small" type="submit" disabled={busy || !urlInput.trim()}>
          Apply
        </button>
      </form>

      {/* Search providers */}
      <form
        className="row gap"
        style={{ marginBottom: 10 }}
        onSubmit={(e) => {
          e.preventDefault();
          void runSearch(query, track);
        }}
      >
        <input
          className="input grow"
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          placeholder="Search artwork (artist, album, title)…"
          aria-label="Search artwork"
        />
        <button className="btn small" type="submit" disabled={searching}>
          <SearchIcon size={14} /> {searching ? "Searching…" : "Search"}
        </button>
      </form>

      {searching && !results && <div className="spinner" style={{ margin: "20px auto" }} />}

      {results && results.length === 0 && (
        <p className="muted small" style={{ textAlign: "center", margin: "14px 0" }}>
          No artwork results found. Try a shorter search or paste an image URL.
        </p>
      )}

      {results && results.length > 0 && (
        <div
          className="artwork-results-grid"
          style={{
            display: "grid",
            gridTemplateColumns: "repeat(auto-fill, minmax(104px, 1fr))",
            gap: 10,
            marginTop: 6,
          }}
        >
          {results.map((r, i) => {
            const selected = override?.mode === "custom" && override.url === r.url;
            return (
              <button
                key={`${r.url}-${i}`}
                type="button"
                disabled={busy}
                onClick={() => void applyCustom(r.url, r.source)}
                style={{
                  position: "relative",
                  borderRadius: 10,
                  overflow: "hidden",
                  background: "var(--bg-3)",
                  border: selected ? "2px solid var(--accent)" : "1px solid var(--line)",
                  textAlign: "left",
                  display: "flex",
                  flexDirection: "column",
                }}
              >
                <div style={{ width: "100%", aspectRatio: "1", position: "relative", background: "var(--bg)" }}>
                  <img
                    src={previewUrl(r.url)}
                    alt={r.title}
                    loading="lazy"
                    referrerPolicy="no-referrer"
                    style={{ width: "100%", height: "100%", objectFit: "cover", display: "block" }}
                  />
                  <span
                    style={{
                      position: "absolute",
                      top: 5,
                      left: 5,
                      fontSize: 10,
                      fontWeight: 700,
                      padding: "2px 6px",
                      borderRadius: 999,
                      background: "rgba(0,0,0,0.72)",
                      color: "#fff",
                      backdropFilter: "blur(6px)",
                    }}
                  >
                    {r.source}
                  </span>
                </div>
                <div style={{ padding: "5px 6px", fontSize: 11 }}>
                  <div className="ellipsis" style={{ fontWeight: 600 }}>
                    {r.title || track.title}
                  </div>
                  <div className="ellipsis muted" style={{ fontSize: 10 }}>
                    {r.width && r.height ? `${r.width}×${r.height}` : r.artist}
                  </div>
                </div>
              </button>
            );
          })}
        </div>
      )}
    </SheetFrame>
  );
}

/** Mounts all 6 global player/track sheets app-wide. */
export function PlayerSheets() {
  return (
    <>
      <AudioEffectsSheet />
      <SleepTimerSheet />
      <ConnectDevicesSheet />
      <LyricsShareSheet />
      <TrackInfoSheet />
      <ArtworkPickerSheet />
    </>
  );
}
