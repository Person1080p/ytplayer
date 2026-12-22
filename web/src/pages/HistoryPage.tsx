import { useEffect, useMemo, useState } from "react";
import { api, isNotConnected, type HistoryEntry } from "../lib/api";
import { playRadio, playTracks } from "../lib/player";
import { TrackRow } from "../components/TrackRow";
import { PlayIcon, SearchIcon } from "../components/Icons";

function toDate(ts: number): Date {
  return new Date(ts > 1e12 ? ts : ts * 1000);
}

function calendarDayKey(d: Date): string {
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, "0");
  const day = String(d.getDate()).padStart(2, "0");
  return `${y}-${m}-${day}`;
}

function formatDayHeading(d: Date): string {
  const now = new Date();
  const today = calendarDayKey(now);
  const yest = new Date(now);
  yest.setDate(now.getDate() - 1);
  const key = calendarDayKey(d);
  if (key === today) return "Today";
  if (key === calendarDayKey(yest)) return "Yesterday";
  const sameYear = d.getFullYear() === now.getFullYear();
  return d.toLocaleDateString(undefined, sameYear ? { month: "short", day: "numeric" } : { month: "short", day: "numeric", year: "numeric" });
}

function formatTimeOfDay(d: Date): string {
  return d.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
}

function sourceDisplay(source: string): { label: string; cls: string } {
  const s = (source || "").toLowerCase();
  if (s === "plex") return { label: "Plex", cls: "plex" };
  if (s === "jellyfin") return { label: "Jellyfin", cls: "jellyfin" };
  if (s === "local" || s === "folder") return { label: "Folder", cls: "local" };
  if (s === "cache" || s === "cached") return { label: "Cached", cls: "cache" };
  return { label: "YouTube", cls: "youtube" };
}

export default function HistoryPage() {
  const [q, setQ] = useState("");
  const [entries, setEntries] = useState<HistoryEntry[] | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let alive = true;
    const t = setTimeout(() => {
      setLoading(true);
      setError(null);
      api
        .history(q.trim() || undefined, 300)
        .then((res) => {
          if (alive) setEntries(res);
        })
        .catch((e) => {
          if (alive && !isNotConnected(e)) setError((e as Error).message);
        })
        .finally(() => {
          if (alive) setLoading(false);
        });
    }, q ? 220 : 0);
    return () => {
      alive = false;
      clearTimeout(t);
    };
  }, [q]);

  const groups = useMemo(() => {
    if (!entries) return [];
    const map = new Map<string, { key: string; label: string; items: HistoryEntry[] }>();
    for (const entry of entries) {
      const d = toDate(entry.playedAt);
      const key = calendarDayKey(d);
      let g = map.get(key);
      if (!g) {
        g = { key, label: formatDayHeading(d), items: [] };
        map.set(key, g);
      }
      g.items.push(entry);
    }
    return [...map.values()];
  }, [entries]);

  const visibleTracks = useMemo(() => (entries ?? []).map((e) => e.track), [entries]);

  return (
    <div className="page">
      <div className="row between wrap" style={{ marginBottom: 8 }}>
        <div>
          <h1 style={{ margin: "4px 0 2px" }}>Listening History</h1>
          <p className="muted small" style={{ margin: 0 }}>
            {entries ? `${entries.length} recent ${entries.length === 1 ? "play" : "plays"}` : "Your recently played songs."}
          </p>
        </div>
        {visibleTracks.length > 0 && (
          <button className="btn small ghost" onClick={() => playTracks(visibleTracks)}>
            <PlayIcon size={14} /> Play all
          </button>
        )}
      </div>

      <div className="search-box">
        <SearchIcon size={18} />
        <input
          className="input"
          type="search"
          placeholder="Filter history by song, artist, or album…"
          value={q}
          onChange={(e) => setQ(e.target.value)}
        />
      </div>

      {error && <p className="error">{error}</p>}
      {loading && !entries && <div className="spinner" />}

      {entries && entries.length === 0 && !loading && (
        <div className="panel">
          <p className="muted" style={{ margin: 0 }}>
            {q.trim() ? `No history matching “${q.trim()}”.` : "Nothing played yet. Songs you listen to will show up here."}
          </p>
        </div>
      )}

      {groups.map((group) => (
        <section key={group.key} style={{ marginBottom: 22 }}>
          <div
            className="row between"
            style={{
              padding: "8px 6px",
              borderBottom: "1px solid var(--border, var(--line))",
              marginBottom: 4,
            }}
          >
            <h2 style={{ margin: 0, fontSize: 16 }}>{group.label}</h2>
            <span className="muted small">
              {group.items.length} {group.items.length === 1 ? "play" : "plays"}
            </span>
          </div>

          <div className="track-list" style={{ marginTop: 4 }}>
            {group.items.map((entry, idx) => {
              const d = toDate(entry.playedAt);
              const src = sourceDisplay(entry.source);
              return (
                <TrackRow
                  key={`${entry.track.videoId}-${entry.playedAt}-${idx}`}
                  track={entry.track}
                  onPlay={() => playRadio(entry.track)}
                  trailing={
                    <div className="row" style={{ gap: 6, flexShrink: 0, marginLeft: 4 }}>
                      <span className={`badge ${src.cls}`} style={{ marginLeft: 0 }}>
                        {src.label}
                      </span>
                      {entry.scrobbled && (
                        <span
                          title="Scrobbled"
                          aria-label="Scrobbled"
                          style={{
                            display: "inline-flex",
                            alignItems: "center",
                            justifyContent: "center",
                            width: 18,
                            height: 18,
                            borderRadius: "50%",
                            background: "color-mix(in srgb, var(--ok) 20%, transparent)",
                            color: "var(--ok)",
                            fontSize: 11,
                            fontWeight: 700,
                          }}
                        >
                          ✓
                        </span>
                      )}
                      <span
                        className="muted small hide-mobile"
                        style={{ fontVariantNumeric: "tabular-nums", minWidth: 62, textAlign: "right" }}
                      >
                        {formatTimeOfDay(d)}
                      </span>
                    </div>
                  }
                />
              );
            })}
          </div>
        </section>
      ))}
    </div>
  );
}
