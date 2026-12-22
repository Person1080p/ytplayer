import { useNavigate } from "react-router-dom";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { api, fmtTime, isLibraryOnlyId, SOURCE_LABELS, videoStreamUrl, type LyricsResponse, type Track } from "../lib/api";
import { useArtworkOverride } from "../lib/artworkOverrides";
import { isAnyEffectActive, useAudioEffects } from "../lib/audioEffects";
import { useConnect } from "../lib/connect";
import { setLiked, useLibrary } from "../lib/library";
import { activeLyricIndex, parseLRC, type LyricLine } from "../lib/lyricsCard";
import { cycleRepeat, next, playRadio, previous, seek, setVolume, toggle, volumeAdjustable } from "../lib/player";
import { useYoutubeOn } from "../lib/serverStatus";
import { useSleepTimer } from "../lib/sleepTimer";
import { currentTrack, useStore } from "../lib/store";
import {
  AirPlayIcon,
  CardQuoteIcon,
  ChevronDown,
  CloseIcon,
  DevicesIcon,
  HeartFilledIcon,
  HeartIcon,
  LyricsIcon,
  MoonIcon,
  MoreIcon,
  NextIcon,
  PauseIcon,
  PlayIcon,
  PrevIcon,
  QueueIcon,
  RadioIcon,
  RefreshIcon,
  RepeatIcon,
  RepeatOneIcon,
  SlidersIcon,
  VolumeIcon,
  VolumeLowIcon,
  VolumeMuteIcon,
} from "./Icons";
import { artistLink } from "./Shelf";
import { Cover, resolveArtUrl } from "./TrackRow";

const SHOW_REMAINING_KEY = "ytp.showRemaining";

function readShowRemaining(): boolean {
  try {
    return localStorage.getItem(SHOW_REMAINING_KEY) === "1";
  } catch {
    return false;
  }
}

type AirPlayMediaEl = HTMLMediaElement & {
  webkitShowPlaybackTargetPicker?: () => void;
};

const hasAirPlayPicker = (() => {
  if (typeof HTMLMediaElement === "undefined") return false;
  return typeof (HTMLMediaElement.prototype as AirPlayMediaEl).webkitShowPlaybackTargetPicker === "function";
})();

function openAirPlayPicker() {
  const existing = document.querySelector("audio, video") as AirPlayMediaEl | null;
  if (existing && typeof existing.webkitShowPlaybackTargetPicker === "function") {
    existing.webkitShowPlaybackTargetPicker();
    return;
  }
  const probe = new Audio() as AirPlayMediaEl;
  probe.webkitShowPlaybackTargetPicker?.();
}

const YOUTUBE_VIDEO_RE = /^[A-Za-z0-9_-]{11}$/;

/** ♥: filled when the track is in your library or loved on Last.fm; toggles both. */
export function HeartButton({ track, size = 22 }: { track: Track; size?: number }) {
  const inLibrary = useLibrary((s) => s.ids.has(track.videoId));
  const [lastfmLoved, setLastfmLoved] = useState<boolean | null>(null);
  const [busy, setBusy] = useState(false);
  useEffect(() => {
    setLastfmLoved(null);
    let alive = true;
    api
      .liked(track.videoId)
      .then((st) => alive && setLastfmLoved(st.lastfmLoved ?? null))
      .catch(() => {});
    return () => {
      alive = false;
    };
  }, [track.videoId]);
  const liked = inLibrary || lastfmLoved === true;
  return (
    <button
      className={`icon-btn heart ${liked ? "on" : ""}`}
      aria-label={liked ? "Remove from library" : "Add to library"}
      aria-pressed={liked}
      disabled={busy}
      onClick={async () => {
        setBusy(true);
        const st = await setLiked(track, !liked);
        if (st) setLastfmLoved(st.lastfmLoved ?? null);
        setBusy(false);
      }}
    >
      {liked ? <HeartFilledIcon size={size} /> : <HeartIcon size={size} />}
    </button>
  );
}

function SourceBadge() {
  const source = useStore((s) => s.source);
  const kbps = useStore((s) => s.streamKbps);
  const budget = useStore((s) => s.qualityBudget);
  const buffering = useStore((s) => s.buffering);
  const playing = useStore((s) => s.playing);
  // While the song is loading (or waiting for more of it): a gray "Loading" in its place.
  if (buffering && playing) return <span className="badge loading">Loading</span>;
  if (!source) return null;
  const name = SOURCE_LABELS[source] ?? source;
  const tip = [source === "cache" ? "MP3 copy the server kept from a recent YouTube play" : "", kbps ? `${kbps} kbps` : ""]
    .filter(Boolean)
    .join(" · ");
  // Show the bitrate when quality is being limited for the connection.
  return (
    <span className={`badge ${source}`} title={tip || undefined}>
      {name}
      {budget != null && kbps ? ` · ${kbps} kbps` : ""}
    </span>
  );
}

/** Loaded parts of the track, drawn in gray behind the progress. */
function BufferedRanges({ duration }: { duration: number }) {
  const buffered = useStore((s) => s.buffered);
  if (!duration) return null;
  return (
    <>
      {buffered.map(([a, b], i) => (
        <div
          key={i}
          className="seek-buffered"
          style={{
            left: `${(Math.min(a, duration) / duration) * 100}%`,
            width: `${((Math.min(b, duration) - Math.min(a, duration)) / duration) * 100}%`,
          }}
        />
      ))}
    </>
  );
}

/** Devices with a mouse or trackpad (hover works). */
const POINTER_QUERY = "(hover: hover) and (pointer: fine)";
const PHONE_LANDSCAPE_QUERY = "(orientation: landscape) and (max-height: 500px) and (pointer: coarse)";

function useMedia(query: string) {
  const [matches, setMatches] = useState(() => typeof matchMedia === "function" && matchMedia(query).matches);
  useEffect(() => {
    const m = matchMedia(query);
    const onChange = () => setMatches(m.matches);
    onChange();
    m.addEventListener("change", onChange);
    return () => m.removeEventListener("change", onChange);
  }, [query]);
  return matches;
}

/**
 * Seek bar. `big`: the Now Playing one, with times (clicking the total/remaining label toggles).
 * Otherwise the player bar's progress line, which is a seek bar too where there's a mouse.
 */
function Seekbar({ big = false }: { big?: boolean }) {
  const position = useStore((s) => s.position);
  const duration = useStore((s) => s.duration);
  // While dragging, show where you are without seeking on every move (seek on release).
  const [drag, setDrag] = useState<number | null>(null);
  const [hover, setHover] = useState<number | null>(null);
  const [showRemaining, setShowRemaining] = useState<boolean>(readShowRemaining);
  const ref = useRef<HTMLDivElement>(null);
  const mouse = useMedia(POINTER_QUERY);
  const shown = drag ?? position;
  const pctOf = (t: number) => (duration ? Math.min(100, (t / duration) * 100) : 0);
  const pct = pctOf(shown);

  const toggleRemaining = () => {
    setShowRemaining((prev) => {
      const nextVal = !prev;
      try {
        localStorage.setItem(SHOW_REMAINING_KEY, nextVal ? "1" : "0");
      } catch {
        /* ignore */
      }
      return nextVal;
    });
  };

  if (!big && !mouse) {
    return (
      <div className="mini-progress">
        <BufferedRanges duration={duration} />
        <div className="mini-progress-fill" style={{ width: `${pct}%` }} />
      </div>
    );
  }
  const timeAt = (clientX: number) => {
    const r = ref.current!.getBoundingClientRect();
    return Math.max(0, Math.min(1, (clientX - r.left) / r.width)) * duration;
  };
  const tip = drag ?? hover;
  const hit = (
    <div
      ref={ref}
      className={`seek-hit ${big ? "" : "bar"} ${drag != null ? "dragging" : ""}`}
      role="slider"
      tabIndex={0}
      aria-label="Seek"
      aria-valuemin={0}
      aria-valuemax={Math.round(duration)}
      aria-valuenow={Math.round(shown)}
      aria-valuetext={`${fmtTime(shown)} of ${fmtTime(duration)}`}
      onPointerDown={(e) => {
        if (!duration || e.button !== 0) return;
        e.preventDefault(); // no text selection, no focus jump
        e.currentTarget.setPointerCapture(e.pointerId);
        setDrag(timeAt(e.clientX));
      }}
      onPointerMove={(e) => {
        if (drag != null) setDrag(timeAt(e.clientX));
        else if (e.pointerType === "mouse" && duration) setHover(timeAt(e.clientX));
      }}
      onPointerLeave={() => setHover(null)}
      onPointerUp={(e) => {
        if (drag == null) return;
        seek(timeAt(e.clientX));
        setDrag(null);
      }}
      onPointerCancel={() => setDrag(null)}
      onKeyDown={(e) => {
        const step = { ArrowLeft: -5, ArrowRight: 5, ArrowDown: -10, ArrowUp: 10 }[e.key];
        if (step) seek(position + step);
        else if (e.key === "Home") seek(0);
        else if (e.key === "End") seek(duration);
        else return;
        e.preventDefault();
      }}
    >
      <div className="seek-track">
        <BufferedRanges duration={duration} />
        {hover != null && drag == null && <div className="seek-hover" style={{ width: `${pctOf(hover)}%` }} />}
        <div className="seek-fill" style={{ width: `${pct}%` }} />
        <div className="seek-thumb" style={{ left: `${pct}%` }} />
      </div>
      {tip != null && (
        <div className="seek-tip" style={{ left: `clamp(20px, ${pctOf(tip)}%, calc(100% - 20px))` }}>
          {fmtTime(tip)}
        </div>
      )}
    </div>
  );
  if (!big) return <div className="bar-seek">{hit}</div>;

  const remainingLabel =
    showRemaining && duration > 0 ? `-${fmtTime(Math.max(0, duration - shown))}` : fmtTime(duration);

  return (
    <div className="seek">
      {hit}
      <div className="seek-times">
        <span>{fmtTime(shown)}</span>
        <button
          type="button"
          className="seek-remaining-toggle"
          onClick={toggleRemaining}
          title={showRemaining ? "Showing remaining time (click for total duration)" : "Showing total duration (click for remaining time)"}
          aria-label={showRemaining ? `Remaining ${remainingLabel}. Toggle to total duration.` : `Total ${remainingLabel}. Toggle to remaining time.`}
          style={{
            color: "inherit",
            font: "inherit",
            fontVariantNumeric: "tabular-nums",
            cursor: "pointer",
            padding: "0 2px",
            borderRadius: 4,
          }}
        >
          {remainingLabel}
        </button>
      </div>
    </div>
  );
}

/** Volume slider with a mute button. Not shown on phones and tablets, which always play at full volume. */
function VolumeControl({ className = "" }: { className?: string }) {
  const volume = useStore((s) => s.volume);
  // Level to go back to when unmuting.
  const before = useRef(1);
  if (!volumeAdjustable) return null;
  const Icon = volume === 0 ? VolumeMuteIcon : volume < 0.5 ? VolumeLowIcon : VolumeIcon;
  const pct = Math.round(volume * 100);
  return (
    <div className={`volume ${className}`}>
      <button
        className="icon-btn"
        aria-label={volume === 0 ? "Unmute" : "Mute"}
        title={volume === 0 ? "Unmute" : "Mute"}
        onClick={() => {
          if (volume > 0) {
            before.current = volume;
            setVolume(0);
          } else {
            setVolume(before.current || 1);
          }
        }}
      >
        <Icon size={20} />
      </button>
      <input
        type="range"
        className="volume-range"
        min={0}
        max={1}
        step={0.01}
        value={volume}
        aria-label="Volume"
        aria-valuetext={`${pct}%`}
        title={`Volume ${pct}%`}
        style={{ "--vol": `${pct}%` } as React.CSSProperties}
        onChange={(e) => setVolume(Number(e.target.value))}
        onWheel={(e) => setVolume(volume - Math.sign(e.deltaY) * 0.05)}
      />
    </div>
  );
}

export function PlayerBar() {
  const track = useStore(currentTrack);
  const playing = useStore((s) => s.playing);
  const buffering = useStore((s) => s.buffering);
  const open = useStore((s) => s.setNowPlaying);
  const touchStart = useRef<{ x: number; y: number } | null>(null);
  const swipedRef = useRef(false);

  if (!track) return null;

  const onTouchStart = (e: React.TouchEvent) => {
    if (e.touches.length !== 1) return;
    swipedRef.current = false;
    touchStart.current = { x: e.touches[0].clientX, y: e.touches[0].clientY };
  };

  const onTouchEnd = (e: React.TouchEvent) => {
    const start = touchStart.current;
    touchStart.current = null;
    if (!start || e.changedTouches.length === 0) return;
    const dx = e.changedTouches[0].clientX - start.x;
    const dy = e.changedTouches[0].clientY - start.y;
    if (Math.abs(dx) > 60 && Math.abs(dx) > Math.abs(dy) * 1.3) {
      swipedRef.current = true;
      if (dx < 0) next();
      else previous();
    }
  };

  return (
    <div className="player-bar" onTouchStart={onTouchStart} onTouchEnd={onTouchEnd}>
      <Seekbar />
      <div className="player-bar-inner">
        <button
          className="player-bar-info"
          onClick={() => {
            if (swipedRef.current) {
              swipedRef.current = false;
              return;
            }
            open(true);
          }}
        >
          <Cover src={track.thumbnail} size={44} videoId={track.videoId} />
          <div className="track-text">
            <div className="track-title">{track.title}</div>
            <div className="track-sub">
              {track.artist} <SourceBadge />
            </div>
          </div>
        </button>
        <div className="player-bar-controls">
          <span className="hide-mobile">
            <HeartButton track={track} size={20} />
          </span>
          <button className="icon-btn hide-mobile" onClick={previous} aria-label="Previous">
            <PrevIcon />
          </button>
          <button className={`icon-btn play ${buffering && playing ? "loading" : ""}`} onClick={toggle} aria-label="Play/pause">
            {playing ? <PauseIcon /> : <PlayIcon />}
          </button>
          <button className="icon-btn" onClick={() => next()} aria-label="Next">
            <NextIcon />
          </button>
          <span className="hide-mobile">
            <VolumeControl />
          </span>
        </div>
      </div>
    </div>
  );
}

/** Synchronized muted Music Video pane inside Now Playing. */
function VideoPane({
  track,
  active,
  onFallbackAudio,
}: {
  track: Track;
  active: boolean;
  onFallbackAudio: () => void;
}) {
  const playing = useStore((s) => s.playing);
  const position = useStore((s) => s.position);
  const effects = useAudioEffects();
  const videoRef = useRef<HTMLVideoElement>(null);
  const [fit, setFit] = useState<"contain" | "cover">("contain");
  const [errored, setErrored] = useState(false);

  const src = useMemo(() => videoStreamUrl(track.videoId), [track.videoId]);

  useEffect(() => {
    setErrored(false);
  }, [track.videoId]);

  const syncTime = useCallback((v: HTMLVideoElement, pos: number) => {
    if (v.readyState < 1 || !isFinite(pos)) return;
    if (Math.abs(v.currentTime - pos) > 0.35) {
      try {
        v.currentTime = pos;
      } catch {
        /* ignore unseekable video */
      }
    }
  }, []);

  // Sync play/pause & visibility
  useEffect(() => {
    const v = videoRef.current;
    if (!v) return;
    const syncPlayState = () => {
      if (!active || document.hidden || !playing) {
        v.pause();
      } else {
        syncTime(v, useStore.getState().position);
        v.play().catch(() => {});
      }
    };
    syncPlayState();
    document.addEventListener("visibilitychange", syncPlayState);
    return () => {
      document.removeEventListener("visibilitychange", syncPlayState);
      v.pause();
    };
  }, [active, playing, syncTime, track.videoId]);

  // Sync position drift (> 0.35s)
  useEffect(() => {
    const v = videoRef.current;
    if (!v || !active || document.hidden) return;
    syncTime(v, position);
  }, [position, active, syncTime]);

  // Sync playbackRate
  useEffect(() => {
    const v = videoRef.current;
    if (!v) return;
    try {
      v.playbackRate = effects.playbackSpeed;
    } catch {
      /* ignore */
    }
  }, [effects.playbackSpeed]);

  if (errored) {
    return (
      <div
        className="np-video-error"
        style={{
          width: "100%",
          height: "100%",
          borderRadius: 14,
          background: "var(--bg-2)",
          border: "1px solid var(--line)",
          display: "flex",
          flexDirection: "column",
          alignItems: "center",
          justifyContent: "center",
          gap: 10,
          padding: 16,
          textAlign: "center",
        }}
      >
        <span className="muted small">Video unavailable for this song.</span>
        <button type="button" className="btn small ghost" onClick={onFallbackAudio}>
          Switch to Audio
        </button>
      </div>
    );
  }

  return (
    <div
      className="np-video-wrap"
      style={{
        position: "relative",
        width: "100%",
        height: "100%",
        borderRadius: 14,
        overflow: "hidden",
        background: "#000",
        boxShadow: "0 20px 60px rgba(0, 0, 0, 0.5)",
      }}
    >
      <video
        ref={videoRef}
        src={src}
        playsInline
        muted
        preload="auto"
        onLoadedMetadata={(e) => {
          const v = e.currentTarget;
          v.playbackRate = effects.playbackSpeed;
          syncTime(v, useStore.getState().position);
          if (active && !document.hidden && useStore.getState().playing) {
            v.play().catch(() => {});
          }
        }}
        onError={() => setErrored(true)}
        style={{
          width: "100%",
          height: "100%",
          objectFit: fit,
          display: "block",
          background: "#000",
        }}
      />
      <button
        type="button"
        className="np-video-fit-btn"
        onClick={() => setFit((f) => (f === "contain" ? "cover" : "contain"))}
        title={fit === "contain" ? "Fill frame" : "Fit frame"}
        style={{
          position: "absolute",
          right: 10,
          bottom: 10,
          padding: "4px 10px",
          borderRadius: 999,
          fontSize: 12,
          fontWeight: 600,
          background: "rgba(0, 0, 0, 0.65)",
          color: "#fff",
          border: "1px solid rgba(255, 255, 255, 0.22)",
          backdropFilter: "blur(8px)",
        }}
      >
        {fit === "contain" ? "Fit" : "Fill"}
      </button>
    </div>
  );
}

/** Inline synced/plain lyrics panel inside Now Playing. */
function InlineLyricsPanel({
  track,
  lyrics,
  syncedLines,
  preferSynced,
  loading,
  error,
  onRetry,
  onClose,
  onShareCard,
}: {
  track: Track;
  lyrics: LyricsResponse | null;
  syncedLines: LyricLine[];
  preferSynced: boolean;
  loading: boolean;
  error: string | null;
  onRetry: () => void;
  onClose: () => void;
  onShareCard: () => void;
}) {
  const position = useStore((s) => s.position);
  const useSynced = preferSynced && syncedLines.length > 0;
  const activeIdx = useSynced ? activeLyricIndex(syncedLines, position, 0.2) : -1;

  const scrollRef = useRef<HTMLDivElement>(null);
  const lineRefs = useRef<(HTMLButtonElement | null)[]>([]);
  const [userScrolled, setUserScrolled] = useState(false);
  const resumeTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  const scrollToActive = useCallback((idx: number, smooth = true) => {
    const container = scrollRef.current;
    const el = lineRefs.current[idx];
    if (!container || !el) return;
    const targetTop = el.offsetTop - container.clientHeight / 2 + el.clientHeight / 2;
    container.scrollTo({ top: Math.max(0, targetTop), behavior: smooth ? "smooth" : "auto" });
  }, []);

  useEffect(() => {
    if (!useSynced || userScrolled || activeIdx < 0) return;
    scrollToActive(activeIdx, true);
  }, [activeIdx, useSynced, userScrolled, scrollToActive]);

  useEffect(() => {
    setUserScrolled(false);
    if (resumeTimerRef.current) clearTimeout(resumeTimerRef.current);
  }, [track.videoId]);

  useEffect(() => {
    return () => {
      if (resumeTimerRef.current) clearTimeout(resumeTimerRef.current);
    };
  }, []);

  const pauseAutoFollow = () => {
    if (!useSynced) return;
    setUserScrolled(true);
    if (resumeTimerRef.current) clearTimeout(resumeTimerRef.current);
    resumeTimerRef.current = setTimeout(() => {
      setUserScrolled(false);
    }, 4000);
  };

  const backToCurrent = () => {
    if (resumeTimerRef.current) clearTimeout(resumeTimerRef.current);
    setUserScrolled(false);
    if (activeIdx >= 0) scrollToActive(activeIdx, true);
  };

  return (
    <div
      className="np-lyrics-panel"
      style={{
        position: "relative",
        width: "100%",
        height: "100%",
        borderRadius: 14,
        background: "rgba(15, 15, 18, 0.72)",
        border: "1px solid var(--line)",
        backdropFilter: "blur(16px)",
        display: "flex",
        flexDirection: "column",
        overflow: "hidden",
      }}
    >
      <div
        className="np-lyrics-head"
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          padding: "8px 12px",
          borderBottom: "1px solid var(--line)",
          flexShrink: 0,
        }}
      >
        <div className="row gap">
          <span style={{ fontWeight: 700, fontSize: 13 }}>Lyrics</span>
          {lyrics?.source && (
            <span className="pill" style={{ fontSize: 10, padding: "1px 8px" }}>
              {lyrics.source}
            </span>
          )}
        </div>
        <div className="row" style={{ gap: 2 }}>
          <button
            type="button"
            className="icon-btn"
            aria-label="Share lyrics card"
            title="Share lyrics card"
            onClick={onShareCard}
            style={{ width: 30, height: 30 }}
          >
            <CardQuoteIcon size={15} />
          </button>
          <button
            type="button"
            className="icon-btn"
            aria-label="Close lyrics"
            onClick={onClose}
            style={{ width: 30, height: 30 }}
          >
            <CloseIcon size={16} />
          </button>
        </div>
      </div>

      <div
        ref={scrollRef}
        className="np-lyrics-scroll"
        onWheel={pauseAutoFollow}
        onTouchMove={pauseAutoFollow}
        style={{
          flex: 1,
          overflowY: "auto",
          overscrollBehavior: "contain",
          padding: "16px 16px 40px",
          position: "relative",
        }}
      >
        {loading ? (
          <div className="spinner" style={{ margin: "40px auto" }} />
        ) : error ? (
          <div style={{ textAlign: "center", padding: "32px 12px" }}>
            <p className="muted small" style={{ margin: "0 0 12px" }}>
              {error}
            </p>
            <button type="button" className="btn small ghost" onClick={onRetry}>
              <RefreshIcon size={14} /> Retry
            </button>
          </div>
        ) : useSynced ? (
          <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
            {syncedLines.map((line, i) => {
              const isCurrent = i === activeIdx;
              const isPast = activeIdx >= 0 && i < activeIdx;
              return (
                <button
                  key={`${line.time}-${i}`}
                  ref={(el) => {
                    lineRefs.current[i] = el;
                  }}
                  type="button"
                  className={`lyric-line ${isCurrent ? "active" : ""}`}
                  onClick={() => {
                    seek(line.time);
                    setUserScrolled(false);
                  }}
                  style={{
                    textAlign: "left",
                    fontSize: isCurrent ? 18 : 15,
                    fontWeight: isCurrent ? 700 : 500,
                    lineHeight: 1.4,
                    color: isCurrent ? "var(--text)" : "var(--muted)",
                    opacity: isCurrent ? 1 : isPast ? 0.45 : 0.72,
                    transition: "opacity 0.18s, font-size 0.18s, color 0.18s",
                    padding: "2px 0",
                    cursor: "pointer",
                  }}
                >
                  {line.text || "♪ · · ·"}
                </button>
              );
            })}
            {lyrics?.source && (
              <div className="muted small" style={{ marginTop: 14, fontSize: 11, opacity: 0.75 }}>
                Source: {lyrics.source}
              </div>
            )}
          </div>
        ) : lyrics?.plain ? (
          <div>
            <div style={{ whiteSpace: "pre-wrap", lineHeight: 1.65, fontSize: 14, color: "var(--text)" }}>
              {lyrics.plain}
            </div>
            {lyrics.source && (
              <div className="muted small" style={{ marginTop: 14, fontSize: 11, opacity: 0.75 }}>
                Source: {lyrics.source}
              </div>
            )}
          </div>
        ) : (
          <div style={{ textAlign: "center", padding: "32px 12px" }}>
            <p className="muted small" style={{ margin: "0 0 12px" }}>
              No lyrics found for this song.
            </p>
            <button type="button" className="btn small ghost" onClick={onRetry}>
              <RefreshIcon size={14} /> Retry
            </button>
          </div>
        )}
      </div>

      {useSynced && userScrolled && activeIdx >= 0 && (
        <button
          type="button"
          className="btn small"
          onClick={backToCurrent}
          style={{
            position: "absolute",
            bottom: 10,
            left: "50%",
            transform: "translateX(-50%)",
            fontSize: 12,
            padding: "5px 12px",
            boxShadow: "0 4px 16px rgba(0, 0, 0, 0.45)",
          }}
        >
          Back to current line
        </button>
      )}
    </div>
  );
}

/** Single-line clickable synced lyric preview shown beneath track metadata when lyrics panel is closed. */
function LyricsPreviewLine({
  syncedLines,
  onOpen,
}: {
  syncedLines: LyricLine[];
  onOpen: () => void;
}) {
  const position = useStore((s) => s.position);
  if (syncedLines.length === 0) return null;
  const idx = activeLyricIndex(syncedLines, position, 0.2);
  const currentText = idx >= 0 ? syncedLines[idx]?.text : "";
  const display = currentText || (idx >= 0 ? "♪ · · ·" : syncedLines[0]?.text || "");
  if (!display) return null;

  return (
    <button
      type="button"
      className="np-lyrics-preview"
      onClick={onOpen}
      title="Open synced lyrics"
      style={{
        display: "block",
        margin: "6px auto 0",
        maxWidth: "100%",
        padding: "3px 10px",
        borderRadius: 999,
        background: "rgba(255, 255, 255, 0.06)",
        color: "var(--muted)",
        fontSize: 12.5,
        overflow: "hidden",
        textOverflow: "ellipsis",
        whiteSpace: "nowrap",
      }}
    >
      {display}
    </button>
  );
}

export function NowPlaying() {
  const isOpen = useStore((s) => s.nowPlayingOpen);
  const setOpen = useStore((s) => s.setNowPlaying);
  const track = useStore(currentTrack);
  const playing = useStore((s) => s.playing);
  const buffering = useStore((s) => s.buffering);
  const repeatMode = useStore((s) => s.queue?.repeatMode ?? "off");
  const openMenu = useStore((s) => s.openMenu);
  const openAudioEffects = useStore((s) => s.openAudioEffects);
  const openSleepTimer = useStore((s) => s.openSleepTimer);
  const openConnect = useStore((s) => s.openConnect);
  const openLyricsShare = useStore((s) => s.openLyricsShare);
  const lyricsPrefs = useStore((s) => s.lyricsPrefs);

  const nav = useNavigate();
  const youtube = useYoutubeOn();
  const effects = useAudioEffects();
  const sleep = useSleepTimer();
  const connectDevices = useConnect((s) => s.devices);
  const connectSelfId = useConnect((s) => s.deviceId);
  const artworkOverride = useArtworkOverride(track?.videoId);
  const phoneLandscape = useMedia(PHONE_LANDSCAPE_QUERY);

  const [lyricsOpen, setLyricsOpen] = useState(false);
  const [lyricsData, setLyricsData] = useState<LyricsResponse | null>(null);
  const [lyricsLoading, setLyricsLoading] = useState(false);
  const [lyricsError, setLyricsError] = useState<string | null>(null);
  const [lyricsRetryNonce, setLyricsRetryNonce] = useState(0);

  const [mediaMode, setMediaMode] = useState<"audio" | "video">("audio");
  const swipeStart = useRef<{ x: number; y: number; inLyrics: boolean } | null>(null);

  const isYoutubeTrack = !!track && !isLibraryOnlyId(track.videoId) && YOUTUBE_VIDEO_RE.test(track.videoId);

  // Reset video mode if track cannot play video.
  useEffect(() => {
    if (!isYoutubeTrack && mediaMode === "video") {
      setMediaMode("audio");
    }
  }, [isYoutubeTrack, mediaMode]);

  // Fetch lyrics when Now Playing opens for a track.
  useEffect(() => {
    if (!isOpen || !track) return;
    let alive = true;
    setLyricsLoading(true);
    setLyricsError(null);
    setLyricsData(null);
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
      .catch((e) => {
        if (!alive) return;
        setLyricsError((e as Error).message || "Couldn't load lyrics");
      })
      .finally(() => {
        if (alive) setLyricsLoading(false);
      });
    return () => {
      alive = false;
    };
  }, [isOpen, track?.videoId, lyricsRetryNonce]);

  const syncedLines = useMemo(() => {
    if (!lyricsData?.synced) return [];
    return parseLRC(lyricsData.synced);
  }, [lyricsData?.synced]);

  if (!isOpen || !track) return null;

  const otherDeviceCount = connectDevices.filter((d) => d.deviceId !== connectSelfId).length;
  const anyFxActive = isAnyEffectActive(effects);
  const speedChanged = Math.abs(effects.playbackSpeed - 1.0) >= 0.01;
  const speedLabel = `${effects.playbackSpeed.toFixed(2).replace(/\.?0+$/, "")}×`;
  const sleepBadge = sleep.active ? (sleep.mode === "endOfTrack" ? "End" : sleep.label) : null;
  const bgArt = resolveArtUrl(track.thumbnail, artworkOverride);

  const onSwipeStart = (e: React.TouchEvent) => {
    if (e.touches.length !== 1) return;
    const target = e.target as HTMLElement | null;
    const lyricsScroll = target?.closest(".np-lyrics-scroll") as HTMLElement | null;
    const inLyrics = !!lyricsScroll && lyricsScroll.scrollTop > 4;
    swipeStart.current = { x: e.touches[0].clientX, y: e.touches[0].clientY, inLyrics };
  };

  const onSwipeEnd = (e: React.TouchEvent) => {
    const start = swipeStart.current;
    swipeStart.current = null;
    if (!start || start.inLyrics || e.changedTouches.length === 0) return;
    const dx = e.changedTouches[0].clientX - start.x;
    const dy = e.changedTouches[0].clientY - start.y;
    if (dy > 80 && dy > Math.abs(dx) * 1.3) {
      setOpen(false);
    }
  };

  const utilBtnStyle = (active = false): React.CSSProperties => ({
    display: "inline-flex",
    alignItems: "center",
    gap: 5,
    padding: "6px 10px",
    borderRadius: 999,
    fontSize: 12,
    fontWeight: 600,
    background: active ? "color-mix(in srgb, var(--accent) 20%, var(--bg-3))" : "rgba(255, 255, 255, 0.08)",
    color: active ? "var(--accent)" : "var(--text)",
    border: active ? "1px solid color-mix(in srgb, var(--accent) 55%, transparent)" : "1px solid rgba(255, 255, 255, 0.08)",
    whiteSpace: "nowrap",
    position: "relative",
  });

  const startRadio = () => {
    if (
      window.confirm(
        `Start song radio from “${track.title}”?\n\nYour current song will keep playing, and the rest of your queue will be cleared and replaced with a song radio.`,
      )
    ) {
      playRadio(track);
    }
  };

  return (
    <div className="now-playing">
      <div
        className="np-bg"
        style={bgArt ? ({ "--np-art": `url("${bgArt}")` } as React.CSSProperties) : undefined}
      />

      <header className="np-header" onTouchStart={onSwipeStart} onTouchEnd={onSwipeEnd}>
        <button className="icon-btn" onClick={() => setOpen(false)} aria-label="Close">
          <ChevronDown size={28} />
        </button>

        {isYoutubeTrack ? (
          <div className="tabs np-mode-toggle" role="tablist" aria-label="Playback media mode">
            <button
              type="button"
              role="tab"
              aria-selected={mediaMode === "audio"}
              className={mediaMode === "audio" ? "on" : ""}
              onClick={() => {
                setMediaMode("audio");
              }}
              style={{ padding: "4px 12px", fontSize: 13 }}
            >
              Audio
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={mediaMode === "video"}
              className={mediaMode === "video" ? "on" : ""}
              onClick={() => {
                setMediaMode("video");
                setLyricsOpen(false);
              }}
              style={{ padding: "4px 12px", fontSize: 13 }}
            >
              Video
            </button>
          </div>
        ) : (
          <span className="np-label">Now playing</span>
        )}

        <button className="icon-btn" onClick={() => openMenu(track)} aria-label="More">
          <MoreIcon />
        </button>
      </header>

      <div
        className="np-art"
        onTouchStart={onSwipeStart}
        onTouchEnd={onSwipeEnd}
        style={
          lyricsOpen && !phoneLandscape
            ? {
                width: "100%",
                maxWidth: 520,
                aspectRatio: "auto",
                flex: "1 1 280px",
                minHeight: 220,
                maxHeight: "48vh",
              }
            : undefined
        }
      >
        {lyricsOpen ? (
          <InlineLyricsPanel
            track={track}
            lyrics={lyricsData}
            syncedLines={syncedLines}
            preferSynced={lyricsPrefs.preferSynced}
            loading={lyricsLoading}
            error={lyricsError}
            onRetry={() => setLyricsRetryNonce((n) => n + 1)}
            onClose={() => setLyricsOpen(false)}
            onShareCard={() => openLyricsShare(track)}
          />
        ) : mediaMode === "video" && isYoutubeTrack ? (
          <VideoPane track={track} active={isOpen} onFallbackAudio={() => setMediaMode("audio")} />
        ) : (
          <Cover src={track.thumbnail} size={340} videoId={track.videoId} />
        )}
      </div>

      <div className="np-meta">
        <h2>{track.title}</h2>
        <p>
          {youtube ? (
            <button
              className="link-btn"
              onClick={() => {
                setOpen(false);
                nav(artistLink(track.artist));
              }}
              title="Go to artist"
            >
              {track.artist}
            </button>
          ) : (
            // Artist pages come from YouTube Music, which is off.
            track.artist
          )}
          {track.album ? ` · ${track.album}` : ""}
        </p>
        <SourceBadge />
        {!lyricsOpen && lyricsPrefs.showButton && lyricsPrefs.preferSynced && syncedLines.length > 0 && (
          <LyricsPreviewLine syncedLines={syncedLines} onOpen={() => setLyricsOpen(true)} />
        )}
      </div>

      <Seekbar big />

      <div className="np-controls">
        <HeartButton track={track} />
        <button className="icon-btn" onClick={previous} aria-label="Previous">
          <PrevIcon size={30} />
        </button>
        <button className={`icon-btn play big ${buffering && playing ? "loading" : ""}`} onClick={toggle} aria-label="Play/pause">
          {playing ? <PauseIcon size={34} /> : <PlayIcon size={34} />}
        </button>
        <button className="icon-btn" onClick={() => next()} aria-label="Next">
          <NextIcon size={30} />
        </button>
        <button
          className={`icon-btn repeat-btn ${repeatMode !== "off" ? "on" : ""}`}
          onClick={cycleRepeat}
          aria-label={`Repeat: ${repeatMode}`}
          title={repeatMode === "off" ? "Repeat off" : repeatMode === "all" ? "Repeat all" : "Repeat one"}
          style={
            repeatMode === "off"
              ? { opacity: 0.55 }
              : { color: "var(--accent)", position: "relative" }
          }
        >
          {repeatMode === "one" ? <RepeatOneIcon size={21} /> : <RepeatIcon size={21} />}
        </button>
        <button
          className="icon-btn"
          aria-label="Queue"
          onClick={() => {
            setOpen(false);
            nav("/queue");
          }}
        >
          <QueueIcon />
        </button>
      </div>

      <VolumeControl className="np-volume" />

      {/* Utility row — rendered in BOTH portrait and landscape! */}
      <div
        className="np-utility-row"
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "center",
          flexWrap: "wrap",
          gap: 6,
          width: "100%",
          maxWidth: 520,
          marginTop: phoneLandscape ? 2 : "auto",
        }}
      >
        <button
          type="button"
          className={`np-util-btn ${anyFxActive ? "on" : ""}`}
          onClick={openAudioEffects}
          aria-label="Audio effects and EQ"
          title="Audio effects & EQ"
          style={utilBtnStyle(anyFxActive)}
        >
          <SlidersIcon size={15} />
          {speedChanged ? (
            <span>{speedLabel}</span>
          ) : (
            <>
              <span>EQ</span>
              {anyFxActive && (
                <span
                  style={{
                    width: 6,
                    height: 6,
                    borderRadius: "50%",
                    background: "var(--accent)",
                    display: "inline-block",
                  }}
                />
              )}
            </>
          )}
        </button>

        <button
          type="button"
          className={`np-util-btn ${sleep.active ? "on" : ""}`}
          onClick={openSleepTimer}
          aria-label="Sleep timer"
          title="Sleep timer"
          style={utilBtnStyle(sleep.active)}
        >
          <MoonIcon size={15} />
          <span>{sleepBadge ?? "Sleep"}</span>
        </button>

        {lyricsPrefs.showButton && (
          <button
            type="button"
            className={`np-util-btn ${lyricsOpen ? "on" : ""}`}
            onClick={() => setLyricsOpen((v) => !v)}
            aria-label="Toggle lyrics"
            aria-pressed={lyricsOpen}
            title="Lyrics"
            style={utilBtnStyle(lyricsOpen)}
          >
            <LyricsIcon size={15} />
            <span>Lyrics</span>
          </button>
        )}

        <button
          type="button"
          className="np-util-btn"
          onClick={() => openLyricsShare(track)}
          aria-label="Share lyrics card"
          title="Share lyrics card"
          style={utilBtnStyle(false)}
        >
          <CardQuoteIcon size={15} />
          <span>Card</span>
        </button>

        <button
          type="button"
          className={`np-util-btn ${otherDeviceCount > 0 ? "on" : ""}`}
          onClick={openConnect}
          aria-label="Connect devices"
          title="Connect devices"
          style={utilBtnStyle(otherDeviceCount > 0)}
        >
          <DevicesIcon size={15} />
          <span>Devices</span>
          {otherDeviceCount > 0 && (
            <span
              style={{
                background: "var(--accent)",
                color: "#fff",
                borderRadius: 999,
                fontSize: 10,
                fontWeight: 700,
                padding: "0 5px",
                lineHeight: "15px",
                minWidth: 15,
                textAlign: "center",
              }}
            >
              {otherDeviceCount}
            </span>
          )}
        </button>

        {hasAirPlayPicker && (
          <button
            type="button"
            className="np-util-btn"
            onClick={openAirPlayPicker}
            aria-label="AirPlay output"
            title="AirPlay"
            style={utilBtnStyle(false)}
          >
            <AirPlayIcon size={15} />
            <span>AirPlay</span>
          </button>
        )}

        <button
          type="button"
          className="np-util-btn"
          onClick={startRadio}
          aria-label="Start radio from this song"
          title="Start radio from this song"
          style={utilBtnStyle(false)}
        >
          <RadioIcon size={15} />
          <span>Radio</span>
        </button>
      </div>
    </div>
  );
}
