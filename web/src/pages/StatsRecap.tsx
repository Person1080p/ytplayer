import { useEffect, useMemo, useState } from "react";
import { useNavigate } from "react-router-dom";
import { api, isNotConnected, type DailyStat, type ListeningStats, type StatsPeriod } from "../lib/api";
import { playTracks } from "../lib/player";
import { useProfile } from "../lib/profile";
import { Cover, TrackRow } from "../components/TrackRow";
import { PlayIcon } from "../components/Icons";

const PERIODS: { id: StatsPeriod; label: string }[] = [
  { id: "week", label: "This Week" },
  { id: "month", label: "This Month" },
  { id: "year", label: "This Year" },
  { id: "all", label: "All Time" },
];

function formatDuration(seconds: number): string {
  const mins = Math.max(0, Math.round(seconds / 60));
  if (mins < 60) return `${mins} min`;
  const hours = Math.floor(mins / 60);
  const rem = mins % 60;
  return rem > 0 ? `${hours}h ${rem}m` : `${hours}h`;
}

function formatHour(hour?: number | null): string {
  if (hour == null || !isFinite(hour)) return "—";
  const h = ((Math.floor(hour) % 24) + 24) % 24;
  if (h === 0) return "12 AM";
  if (h < 12) return `${h} AM`;
  if (h === 12) return "12 PM";
  return `${h - 12} PM`;
}

export default function StatsRecap() {
  const nav = useNavigate();
  const activeProfile = useProfile((s) => s.active);
  const [period, setPeriod] = useState<StatsPeriod>("month");
  const [stats, setStats] = useState<ListeningStats | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [selectedIdx, setSelectedIdx] = useState<number | null>(null);
  const [hoveredIdx, setHoveredIdx] = useState<number | null>(null);

  useEffect(() => {
    let alive = true;
    setLoading(true);
    setError(null);
    setSelectedIdx(null);
    setHoveredIdx(null);
    api
      .stats(period)
      .then((res) => {
        if (!alive) return;
        setStats(res);
      })
      .catch((e) => {
        if (!alive || isNotConnected(e)) return;
        setError((e as Error).message);
      })
      .finally(() => {
        if (alive) setLoading(false);
      });
    return () => {
      alive = false;
    };
  }, [period]);

  const daily = stats?.daily ?? [];
  const maxDailyValue = useMemo(() => {
    let max = 1;
    for (const d of daily) {
      const val = d.seconds > 0 ? d.seconds : d.plays * 180;
      if (val > max) max = val;
    }
    return max;
  }, [daily]);

  const inspectedIdx = hoveredIdx ?? selectedIdx;
  const inspectedDay: DailyStat | null = inspectedIdx != null && daily[inspectedIdx] ? daily[inspectedIdx] : null;

  const podium = useMemo(() => {
    const top = stats?.topArtists.slice(0, 3) ?? [];
    if (top.length < 3) return top.map((a, i) => ({ artist: a, rank: i + 1 }));
    // Visual podium order: #2 (left), #1 (center, tallest), #3 (right)
    return [
      { artist: top[1], rank: 2 },
      { artist: top[0], rank: 1 },
      { artist: top[2], rank: 3 },
    ];
  }, [stats?.topArtists]);

  const topTrackList = useMemo(() => stats?.topTracks.map((t) => t.track) ?? [], [stats?.topTracks]);

  const periodLabel = PERIODS.find((p) => p.id === period)?.label ?? "Recap";
  const profileBadge = (stats?.profile || activeProfile) === "fresh" ? "Fresh Start Profile" : "Main Profile";

  return (
    <div className="page">
      <div className="row between wrap" style={{ marginBottom: 14 }}>
        <div>
          <h1 style={{ margin: "4px 0 2px" }}>Listening Recap</h1>
          <p className="muted small" style={{ margin: 0 }}>
            Your listening habits, top artists, and most-played songs.
          </p>
        </div>
        <div className="tabs" role="tablist" aria-label="Recap period">
          {PERIODS.map((p) => (
            <button
              key={p.id}
              role="tab"
              aria-selected={period === p.id}
              className={period === p.id ? "on" : ""}
              onClick={() => setPeriod(p.id)}
            >
              {p.label}
            </button>
          ))}
        </div>
      </div>

      {error && <p className="error">{error}</p>}
      {loading && !stats && <div className="spinner" />}

      {stats && (
        <>
          {/* Hero Summary Card */}
          <section
            className="panel"
            style={{
              background:
                "linear-gradient(135deg, color-mix(in srgb, var(--accent) 20%, var(--surface, var(--bg-2))) 0%, color-mix(in srgb, var(--accent-2, #7c3aed) 18%, var(--surface, var(--bg-2))) 100%)",
              borderColor: "color-mix(in srgb, var(--accent) 32%, var(--border, var(--line)))",
              padding: "20px 22px",
              opacity: loading ? 0.7 : 1,
              transition: "opacity 0.15s",
            }}
          >
            <div className="row between wrap" style={{ gap: 10, marginBottom: 12 }}>
              <div className="row gap wrap">
                <span
                  className="pill"
                  style={{
                    background: "color-mix(in srgb, var(--bg) 55%, transparent)",
                    color: "var(--text)",
                    border: "1px solid var(--border, var(--line))",
                  }}
                >
                  {profileBadge}
                </span>
                <span className="muted small">{periodLabel}</span>
              </div>
              <span
                className="pill"
                style={{
                  background:
                    stats.streakDays > 0
                      ? "color-mix(in srgb, var(--accent) 26%, var(--bg))"
                      : "var(--surface-2, var(--bg-3))",
                  color: stats.streakDays > 0 ? "var(--text)" : "var(--muted)",
                  border: "1px solid color-mix(in srgb, var(--accent) 40%, transparent)",
                }}
              >
                🔥 {stats.streakDays} {stats.streakDays === 1 ? "day" : "days"} streak
              </span>
            </div>

            <div className="row wrap" style={{ gap: 28, alignItems: "baseline" }}>
              <div>
                <div style={{ fontSize: "clamp(32px, 6vw, 44px)", fontWeight: 800, lineHeight: 1.1 }}>
                  {formatDuration(stats.totalSeconds)}
                </div>
                <div className="muted small" style={{ marginTop: 4 }}>
                  {Math.round(stats.totalSeconds / 60).toLocaleString()} minutes listened
                </div>
              </div>
              <div>
                <div style={{ fontSize: "clamp(24px, 4vw, 32px)", fontWeight: 700, lineHeight: 1.1 }}>
                  {stats.totalPlays.toLocaleString()}
                </div>
                <div className="muted small" style={{ marginTop: 4 }}>
                  total {stats.totalPlays === 1 ? "play" : "plays"}
                </div>
              </div>
            </div>
          </section>

          {/* 4 Metric Tiles */}
          <section
            style={{
              display: "grid",
              gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))",
              gap: 12,
              marginBottom: 18,
            }}
          >
            <div className="panel" style={{ marginBottom: 0, padding: "14px 16px" }}>
              <div className="muted small">Listening Streak</div>
              <div style={{ fontSize: 24, fontWeight: 700, marginTop: 4 }}>
                {stats.streakDays} {stats.streakDays === 1 ? "day" : "days"}
              </div>
              <div className="muted small" style={{ marginTop: 2 }}>
                Consecutive active days
              </div>
            </div>

            <div className="panel" style={{ marginBottom: 0, padding: "14px 16px" }}>
              <div className="muted small">Unique Artists &amp; Tracks</div>
              <div style={{ fontSize: 24, fontWeight: 700, marginTop: 4 }}>
                {stats.uniqueArtists.toLocaleString()}
                <span className="muted" style={{ fontSize: 15, fontWeight: 500 }}>
                  {" "}
                  artists
                </span>
              </div>
              <div className="muted small" style={{ marginTop: 2 }}>
                {stats.uniqueTracks.toLocaleString()} unique {stats.uniqueTracks === 1 ? "track" : "tracks"}
              </div>
            </div>

            <div className="panel" style={{ marginBottom: 0, padding: "14px 16px" }}>
              <div className="muted small">Peak Listening Hour</div>
              <div style={{ fontSize: 24, fontWeight: 700, marginTop: 4 }}>{formatHour(stats.peakHour)}</div>
              <div className="muted small" style={{ marginTop: 2 }}>
                Most active time of day
              </div>
            </div>

            <div className="panel" style={{ marginBottom: 0, padding: "14px 16px" }}>
              <div className="muted small">Active Days &amp; Pace</div>
              <div style={{ fontSize: 24, fontWeight: 700, marginTop: 4 }}>
                {stats.activeDays} {stats.activeDays === 1 ? "day" : "days"}
              </div>
              <div className="muted small" style={{ marginTop: 2 }}>
                {stats.avgPlaysPerDay.toFixed(1)} avg plays / active day
              </div>
            </div>
          </section>

          {/* Interactive Daily Listening Bar Chart */}
          <section className="panel">
            <div className="row between wrap" style={{ marginBottom: 14, gap: 8 }}>
              <div>
                <h2 style={{ margin: 0 }}>Daily Listening</h2>
                <div className="muted small">Click or hover a bar to inspect that day</div>
              </div>
              {inspectedDay ? (
                <div
                  style={{
                    background: "var(--surface-2, var(--bg-3))",
                    border: "1px solid var(--border, var(--line))",
                    borderRadius: 10,
                    padding: "6px 12px",
                    fontSize: 13,
                  }}
                >
                  <strong>{inspectedDay.label || inspectedDay.date}</strong>{" "}
                  <span className="muted">({inspectedDay.date})</span> ·{" "}
                  <strong>{inspectedDay.plays}</strong> {inspectedDay.plays === 1 ? "play" : "plays"} ·{" "}
                  <strong>{Math.round(inspectedDay.seconds / 60)} min</strong>
                </div>
              ) : (
                <div className="muted small">
                  {daily.length > 0 ? `${daily.length} day window` : "No listening data yet"}
                </div>
              )}
            </div>

            {daily.length === 0 ? (
              <p className="muted small" style={{ margin: "12px 0" }}>
                Play some songs and your daily listening activity will appear here.
              </p>
            ) : (
              <div
                style={{
                  display: "flex",
                  alignItems: "flex-end",
                  gap: daily.length > 20 ? 4 : 8,
                  height: 170,
                  padding: "12px 4px 4px",
                  overflowX: "auto",
                }}
              >
                {daily.map((d, i) => {
                  const raw = d.seconds > 0 ? d.seconds : d.plays * 180;
                  const pct = d.plays > 0 ? Math.max(8, Math.round((raw / maxDailyValue) * 100)) : 3;
                  const isActive = inspectedIdx === i;
                  const showLabel =
                    daily.length <= 10 || i === 0 || i === daily.length - 1 || i % Math.ceil(daily.length / 7) === 0;
                  return (
                    <button
                      key={`${d.date}-${i}`}
                      type="button"
                      onMouseEnter={() => setHoveredIdx(i)}
                      onMouseLeave={() => setHoveredIdx((cur) => (cur === i ? null : cur))}
                      onFocus={() => setHoveredIdx(i)}
                      onClick={() => setSelectedIdx((cur) => (cur === i ? null : i))}
                      title={`${d.date}: ${d.plays} plays (${Math.round(d.seconds / 60)} min)`}
                      aria-label={`${d.date}: ${d.plays} plays, ${Math.round(d.seconds / 60)} minutes`}
                      style={{
                        flex: daily.length > 35 ? "0 0 14px" : "1 1 0",
                        minWidth: daily.length > 35 ? 12 : 16,
                        height: "100%",
                        display: "flex",
                        flexDirection: "column",
                        justifyContent: "flex-end",
                        alignItems: "center",
                        gap: 6,
                        cursor: "pointer",
                      }}
                    >
                      <div
                        style={{
                          width: "100%",
                          maxWidth: 34,
                          height: `${pct}%`,
                          borderRadius: "6px 6px 2px 2px",
                          background:
                            d.plays === 0
                              ? "var(--surface-2, var(--bg-3))"
                              : isActive
                                ? "var(--text)"
                                : "var(--accent)",
                          opacity: d.plays === 0 ? 0.5 : isActive ? 1 : 0.82,
                          transition: "height 0.2s ease, background 0.12s ease, opacity 0.12s ease",
                        }}
                      />
                      <span
                        className="muted"
                        style={{
                          fontSize: 10,
                          lineHeight: 1,
                          whiteSpace: "nowrap",
                          visibility: showLabel ? "visible" : "hidden",
                        }}
                      >
                        {d.label}
                      </span>
                    </button>
                  );
                })}
              </div>
            )}
          </section>

          {/* Top Artists Podium + Ranked List */}
          <section className="panel">
            <h2 style={{ marginBottom: 14 }}>Top Artists</h2>
            {stats.topArtists.length === 0 ? (
              <p className="muted small" style={{ margin: 0 }}>
                No artist plays recorded in this period yet.
              </p>
            ) : (
              <>
                {/* Top 3 Podium */}
                <div
                  style={{
                    display: "grid",
                    gridTemplateColumns: `repeat(${Math.min(3, podium.length)}, minmax(0, 1fr))`,
                    gap: 12,
                    alignItems: "end",
                    marginBottom: 18,
                  }}
                >
                  {podium.map(({ artist, rank }) => {
                    const isFirst = rank === 1;
                    return (
                      <button
                        key={artist.artist}
                        type="button"
                        onClick={() => nav(`/artist?name=${encodeURIComponent(artist.artist)}`)}
                        style={{
                          display: "flex",
                          flexDirection: "column",
                          alignItems: "center",
                          textAlign: "center",
                          gap: 8,
                          padding: isFirst ? "18px 12px" : "14px 10px",
                          borderRadius: 14,
                          background: isFirst
                            ? "color-mix(in srgb, var(--accent) 14%, var(--surface-2, var(--bg-3)))"
                            : "var(--surface-2, var(--bg-3))",
                          border: isFirst
                            ? "1px solid color-mix(in srgb, var(--accent) 45%, transparent)"
                            : "1px solid var(--border, var(--line))",
                        }}
                      >
                        <span
                          className="pill"
                          style={{
                            background: isFirst ? "var(--accent)" : "var(--surface, var(--bg-2))",
                            color: isFirst ? "#fff" : "var(--muted)",
                            fontSize: 11,
                          }}
                        >
                          #{rank}
                        </span>
                        <Cover
                          src={artist.thumbnail}
                          size={isFirst ? 80 : 64}
                          round
                          videoId={artist.sampleVideoId}
                        />
                        <div
                          style={{
                            fontWeight: 700,
                            fontSize: isFirst ? 15 : 14,
                            maxWidth: "100%",
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {artist.artist}
                        </div>
                        <div className="muted small">
                          {artist.plays} {artist.plays === 1 ? "play" : "plays"} · {formatDuration(artist.seconds)}
                        </div>
                      </button>
                    );
                  })}
                </div>

                {/* Full Ranked List */}
                <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
                  {stats.topArtists.map((a, idx) => (
                    <button
                      key={`${a.artist}-${idx}`}
                      type="button"
                      className="track-row"
                      onClick={() => nav(`/artist?name=${encodeURIComponent(a.artist)}`)}
                      style={{ width: "100%", padding: "8px 10px", textAlign: "left" }}
                    >
                      <span
                        className="muted"
                        style={{
                          width: 26,
                          textAlign: "right",
                          fontWeight: 700,
                          fontVariantNumeric: "tabular-nums",
                          flexShrink: 0,
                        }}
                      >
                        {idx + 1}
                      </span>
                      <Cover src={a.thumbnail} size={40} round videoId={a.sampleVideoId} />
                      <div className="track-text" style={{ marginLeft: 4 }}>
                        <div className="track-title">{a.artist}</div>
                        <div className="track-sub">{formatDuration(a.seconds)}</div>
                      </div>
                      <span className="pill">
                        {a.plays} {a.plays === 1 ? "play" : "plays"}
                      </span>
                    </button>
                  ))}
                </div>
              </>
            )}
          </section>

          {/* Top Tracks */}
          <section className="panel">
            <div className="row between wrap" style={{ marginBottom: 10 }}>
              <h2 style={{ margin: 0 }}>Top Tracks</h2>
              {topTrackList.length > 0 && (
                <button className="btn small" onClick={() => playTracks(topTrackList)}>
                  <PlayIcon size={14} /> Play all
                </button>
              )}
            </div>
            {stats.topTracks.length === 0 ? (
              <p className="muted small" style={{ margin: 0 }}>
                No track plays recorded in this period yet.
              </p>
            ) : (
              <div className="track-list">
                {stats.topTracks.map((entry, idx) => (
                  <TrackRow
                    key={`${entry.track.videoId}-${idx}`}
                    track={entry.track}
                    onPlay={() => playTracks(topTrackList, idx)}
                    leading={
                      <span
                        className="muted"
                        style={{
                          width: 24,
                          textAlign: "right",
                          fontWeight: 700,
                          fontSize: 13,
                          fontVariantNumeric: "tabular-nums",
                          flexShrink: 0,
                        }}
                      >
                        {idx + 1}
                      </span>
                    }
                    trailing={
                      <span className="pill" title={`${entry.plays} plays · ${formatDuration(entry.seconds)}`}>
                        {entry.plays}×
                      </span>
                    }
                  />
                ))}
              </div>
            )}
          </section>
        </>
      )}
    </div>
  );
}
