import { useCallback, useEffect, useMemo, useState } from "react";
import { useNavigate, useParams } from "react-router-dom";
import { api, isNotConnected, type SavedScrobblePlaylistDetail } from "../lib/api";
import {
  downloadCollection,
  isOfflineStorageSupported,
  removeDownload,
  useOfflineDownloads,
} from "../lib/offlineDownloads";
import { enqueue, playTracks } from "../lib/player";
import { useStore } from "../lib/store";
import { Cover, TrackList } from "../components/TrackRow";
import { BackIcon, ListIcon, PlayIcon, QueueIcon, ShuffleIcon, TrashIcon } from "../components/Icons";

function shuffled<T>(a: T[]): T[] {
  const b = [...a];
  for (let i = b.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [b[i], b[j]] = [b[j], b[i]];
  }
  return b;
}

function serviceLabel(targetId: string): string {
  const id = (targetId || "").toLowerCase();
  if (id === "listenbrainz") return "ListenBrainz";
  if (id === "lastfm") return "Last.fm";
  if (id === "librefm") return "Libre.fm";
  if (id === "maloja") return "Maloja";
  if (id === "koito") return "Koito";
  if (id === "custom") return "Custom Scrobbler";
  return targetId || "Scrobble Service";
}

function formatSyncedAt(ts: number): string {
  if (!ts) return "Never";
  const d = new Date(ts > 1e12 ? ts : ts * 1000);
  return d.toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
}

export default function ScrobblePlaylistPage() {
  const { id = "" } = useParams();
  const nav = useNavigate();
  const pickPlaylist = useStore((s) => s.pickPlaylist);
  const toast = useStore((s) => s.toastMsg);

  const [pl, setPl] = useState<SavedScrobblePlaylistDetail | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [syncing, setSyncing] = useState(false);
  const [deleting, setDeleting] = useState(false);

  const offline = useOfflineDownloads();

  const load = useCallback(async () => {
    setError(null);
    try {
      setPl(await api.scrobblePlaylist(id));
    } catch (e) {
      if (!isNotConnected(e)) setError((e as Error).message);
    }
  }, [id]);

  useEffect(() => {
    setPl(null);
    void load();
  }, [load]);

  const downloadStats = useMemo(() => {
    const tracks = pl?.tracks ?? [];
    const uniqueIds = [...new Set(tracks.map((t) => t.videoId).filter(Boolean))];
    const downloadedSet = new Set(offline.items.map((it) => it.track.videoId));
    let downloaded = 0;
    let active = 0;
    for (const vid of uniqueIds) {
      if (downloadedSet.has(vid)) downloaded++;
      const task = offline.tasks[vid];
      if (task && (task.status === "queued" || task.status === "downloading")) active++;
    }
    return { total: uniqueIds.length, downloaded, active, uniqueIds };
  }, [pl?.tracks, offline.items, offline.tasks]);

  const handleSync = async () => {
    setSyncing(true);
    try {
      const updated = await api.syncScrobblePlaylist(id);
      setPl(updated);
      toast(`Synced “${updated.title}” (${updated.tracks.length} tracks)`);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setSyncing(false);
    }
  };

  const handleDownloadAll = async () => {
    if (!pl || !pl.tracks.length) return;
    if (!isOfflineStorageSupported()) {
      toast("Offline downloads require HTTPS or localhost");
      return;
    }
    toast(`Downloading ${pl.tracks.length} tracks…`);
    await downloadCollection(pl.tracks, (t) => "/api/stream/" + encodeURIComponent(t.videoId));
  };

  const handleRemoveDownloads = async () => {
    if (!downloadStats.uniqueIds.length) return;
    await Promise.all(downloadStats.uniqueIds.map((vid) => removeDownload(vid)));
    toast("Removed offline downloads for this playlist");
  };

  const handleDelete = async () => {
    if (!pl) return;
    if (!window.confirm(`Delete “${pl.title}” from your saved scrobble playlists?`)) return;
    setDeleting(true);
    try {
      await api.deleteScrobblePlaylist(id);
      toast(`Deleted “${pl.title}”`);
      nav("/playlists", { replace: true });
    } catch (e) {
      toast((e as Error).message);
      setDeleting(false);
    }
  };

  const allDownloaded = downloadStats.total > 0 && downloadStats.downloaded === downloadStats.total;

  return (
    <div className="page">
      <button className="btn ghost small" onClick={() => nav(-1)}>
        <BackIcon size={16} /> Back
      </button>

      {error && <p className="error">{error}</p>}
      {!pl && !error && <div className="spinner" />}

      {pl && (
        <>
          <div className="collection-head">
            <Cover src={pl.tracks[0]?.thumbnail} size={120} videoId={pl.tracks[0]?.videoId} />
            <div style={{ minWidth: 0 }}>
              <div className="row gap wrap" style={{ marginBottom: 6 }}>
                <span
                  className="pill"
                  style={{
                    background: "color-mix(in srgb, var(--accent) 20%, var(--surface-2, var(--bg-3)))",
                    color: "var(--text)",
                  }}
                >
                  {serviceLabel(pl.targetId)}
                </span>
              </div>
              <h1>{pl.title}</h1>
              {pl.subtitle && (
                <p className="muted" style={{ margin: "2px 0 4px" }}>
                  {pl.subtitle}
                </p>
              )}
              <p className="muted small" style={{ margin: 0 }}>
                {pl.tracks.length} {pl.tracks.length === 1 ? "track" : "tracks"} · Last synced{" "}
                {formatSyncedAt(pl.syncedAt)}
              </p>
            </div>
          </div>

          <div className="row gap wrap" style={{ marginBottom: 14 }}>
            {pl.tracks.length > 0 && (
              <>
                <button className="btn" onClick={() => playTracks(pl.tracks)}>
                  <PlayIcon size={16} /> Play
                </button>
                <button className="btn ghost" onClick={() => playTracks(shuffled(pl.tracks))}>
                  <ShuffleIcon size={16} /> Shuffle
                </button>
                <button className="btn ghost" onClick={() => enqueue(pl.tracks, "end")}>
                  <QueueIcon size={16} /> Queue all
                </button>
              </>
            )}
            <button className="btn ghost" disabled={syncing} onClick={handleSync}>
              {syncing ? "Syncing…" : "Sync now"}
            </button>
            {pl.tracks.length > 0 && (
              <>
                <button className="btn ghost" onClick={() => pickPlaylist(pl.tracks)}>
                  <ListIcon size={16} /> Save as local playlist
                </button>
                {allDownloaded ? (
                  <button className="btn ghost on" onClick={handleRemoveDownloads}>
                    Downloaded ({downloadStats.downloaded}/{downloadStats.total}) · Remove
                  </button>
                ) : (
                  <button
                    className="btn ghost"
                    disabled={downloadStats.active > 0}
                    onClick={handleDownloadAll}
                  >
                    {downloadStats.active > 0
                      ? `Downloading (${downloadStats.downloaded}/${downloadStats.total})…`
                      : downloadStats.downloaded > 0
                        ? `Download all (${downloadStats.downloaded}/${downloadStats.total})`
                        : "Download all"}
                  </button>
                )}
              </>
            )}
            <button className="btn ghost danger" disabled={deleting} onClick={handleDelete}>
              <TrashIcon size={16} /> {deleting ? "Deleting…" : "Delete"}
            </button>
          </div>

          {pl.tracks.length === 0 ? (
            <p className="muted">This playlist has no tracks yet. Try clicking Sync now.</p>
          ) : (
            <TrackList tracks={pl.tracks} onPlay={(i) => playTracks(pl.tracks, i)} />
          )}
        </>
      )}
    </div>
  );
}
