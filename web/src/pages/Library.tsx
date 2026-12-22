import { useCallback, useEffect, useMemo, useState } from "react";
import { useNavigate, useSearchParams } from "react-router-dom";
import {
  api,
  fmtTime,
  isLibraryOnlyId,
  libraryApi,
  libraryItem,
  SOURCE_LABELS,
  type ImportJob,
  type LikedEntry,
  type PinnedItem,
  type ScrobbleTargetStatus,
  type SourceId,
  type Status,
  type Track,
} from "../lib/api";
import { fetchStatus, sourceConnected, youtubeOn } from "../lib/serverStatus";
import { enqueue, playRadio, playTracks } from "../lib/player";
import { useStore } from "../lib/store";
import {
  BackIcon,
  CloseIcon,
  ListIcon,
  MatchIcon,
  PlayIcon,
  PlayNextIcon,
  QueueIcon,
  ShuffleIcon,
  TrashIcon,
} from "../components/Icons";
import { isLibrarySource, Sheet } from "../components/Sheets";
import { artistLink } from "../components/Shelf";
import { loadLibraryIds } from "../lib/library";
import { Cover, TrackRow } from "../components/TrackRow";
import { removeDownload, useOfflineDownloads } from "../lib/offlineDownloads";
import { randomFolderTracks, useMusicFolder } from "../lib/localFolder";

const PROVIDERS: Record<string, string> = {
  local: "Added here",
  ytmusic: "YouTube Music",
  lastfm: "Last.fm",
  "lastfm-loved": "Last.fm loved",
  "lastfm-top": "Last.fm top",
  "lastfm-recent": "Last.fm recent",
  listenbrainz: "ListenBrainz",
  "listenbrainz-loved": "ListenBrainz loved",
  "listenbrainz-top": "ListenBrainz top",
  "listenbrainz-recent": "ListenBrainz recent",
  librefm: "Libre.fm",
  "librefm-loved": "Libre.fm loved",
  "librefm-top": "Libre.fm top",
  "librefm-recent": "Libre.fm recent",
  custom: "Custom scrobbler",
  "custom-loved": "Custom loved",
  "custom-top": "Custom top",
  "custom-recent": "Custom recent",
  spotify: "Spotify",
  deezer: "Deezer",
  demus: "Demus",
  file: "File",
  rematch: "Retry unmatched",
  "lastfm-sync": "Last.fm two-way sync",
};

type LibraryMode = "songs" | "artists" | "albums" | "downloaded";
type SortField = "date" | "title" | "artist" | "duration";

function formatBytes(bytes: number): string {
  if (bytes >= 1e9) return `${(bytes / 1e9).toFixed(2)} GB`;
  if (bytes >= 1e6) return `${(bytes / 1e6).toFixed(1)} MB`;
  if (bytes >= 1e3) return `${Math.round(bytes / 1e3)} KB`;
  return `${bytes} B`;
}

function JobRow({ job }: { job: ImportJob }) {
  const pct = job.total ? Math.round((job.done / job.total) * 100) : 0;
  return (
    <div className="job">
      <div className="row between">
        <strong>{PROVIDERS[job.provider] ?? job.provider}</strong>
        <span className={`muted small status-${job.status}`}>
          {job.status === "running" ? `${job.done}/${job.total || "?"}` : job.status} · {job.matched} matched
        </span>
      </div>
      {job.status === "running" && (
        <div className="progress">
          <div style={{ width: `${pct}%` }} />
        </div>
      )}
      {job.note && <div className="muted small">{job.note}</div>}
      {job.error && <div className="error small">{job.error}</div>}
    </div>
  );
}

function ImportPanel({ status, onStarted }: { status: Status | null; onStarted: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [deezerId, setDeezerId] = useState("");
  const [deezerToken, setDeezerToken] = useState("");
  const [text, setText] = useState("");
  const [file, setFile] = useState<File | null>(null);
  const [targets, setTargets] = useState<ScrobbleTargetStatus[]>([]);
  const ready = !!file || !!text.trim();
  const youtube = youtubeOn(status);

  useEffect(() => {
    if (status?.deezer.userId) setDeezerId(status.deezer.userId);
  }, [status]);

  useEffect(() => {
    api
      .scrobbleTargets()
      .then((r) => setTargets(r.targets ?? []))
      .catch(() => {});
  }, [status]);

  const run = async (p: Promise<unknown>, label: string) => {
    try {
      await p;
      toast(`${label} import started`);
      onStarted();
      return true;
    } catch (e) {
      toast((e as Error).message);
      return false;
    }
  };

  const importOther = (lazy: boolean) => {
    const label = `${file ? file.name : "Pasted list"}${lazy ? "" : " (complete)"}`;
    const p = file ? api.library.importFile(file, "file", { lazy }) : api.library.importText(text, { lazy });
    return run(p, label).then((ok) => {
      if (!ok) return;
      setFile(null);
      setText("");
    });
  };

  const connectedTargets = targets.filter((t) => t.connected);
  const pace = status?.prefs.importPace;

  return (
    <div className="panel">
      <h2>Import liked tracks</h2>
      <p className="muted small">
        {youtube
          ? "Tracks from other services are matched to YouTube Music automatically. Copies in your libraries (Plex, Jellyfin, music folder) are used for playback when available."
          : "YouTube is off, so imported songs are matched to your libraries (Plex, Jellyfin, music folder) when they play."}
      </p>
      {status && youtube && (
        <label className="field">
          <span className="small muted">
            Matching speed — slower means fewer refusals from YouTube (it pauses and retries when they happen)
          </span>
          <select
            className="input"
            value={status.prefs.importPace}
            onChange={(e) =>
              api.setPrefs({ ...status.prefs, importPace: e.target.value as typeof status.prefs.importPace }).then(onStarted)
            }
          >
            <option value="original">Original · no spacing, no retries (fastest; refused songs are marked to retry)</option>
            <option value="normal">Normal · about 4 s per song (~3 h for 2,700)</option>
            <option value="slow">Slow · about 8 s per song (~6 h for 2,700)</option>
            <option value="very_slow">Very slow · about 16 s per song (~12 h for 2,700)</option>
          </select>
        </label>
      )}

      {youtube && (
        <div className="import-row">
          <div>
            <strong>YouTube Music</strong>
            <div className="muted small">{status?.ytmusic.authenticated ? "Cookie configured" : "Needs cookie in Settings"}</div>
          </div>
          <button className="btn" disabled={!status?.ytmusic.authenticated} onClick={() => run(api.library.importYtMusic(), "YouTube Music")}>
            Import
          </button>
        </div>
      )}

      {connectedTargets.length > 0 ? (
        connectedTargets.map((target) => (
          <div key={target.id} className="import-row column">
            <div className="row between wrap">
              <div>
                <strong>{target.name}</strong>
                <div className="muted small">
                  Connected{target.username ? ` as ${target.username}` : target.endpoint ? ` · ${target.endpoint}` : ""}
                </div>
              </div>
              <div className="row gap wrap">
                <button
                  className="btn ghost small"
                  onClick={() => run(api.importScrobbleTarget(target.id, "loved", pace), `${target.name} loved`)}
                >
                  Import Loved
                </button>
                <button
                  className="btn ghost small"
                  onClick={() => run(api.importScrobbleTarget(target.id, "top", pace), `${target.name} top tracks`)}
                >
                  Import Top Tracks
                </button>
                <button
                  className="btn ghost small"
                  onClick={() => run(api.importScrobbleTarget(target.id, "recent", pace), `${target.name} recent listens`)}
                >
                  Import Recent Listens
                </button>
                {target.id === "lastfm" && (
                  <button
                    className="btn small"
                    onClick={() =>
                      confirm(
                        "Two-way sync: every library song not yet loved on Last.fm gets loved, and loved tracks not in the library are added.\n\nAfter this first sync, removing a song on one side removes it on the other.",
                      ) && run(api.library.syncLastfm(), "Last.fm sync")
                    }
                  >
                    Sync both ways
                  </button>
                )}
              </div>
            </div>
            {target.id === "lastfm" && status?.lastfm.connected && (
              <label className="field" style={{ marginTop: 8 }}>
                <span className="small muted">Every day</span>
                <select
                  className="input"
                  value={status.prefs.lastfmSync}
                  onChange={(e) =>
                    api.setPrefs({ ...status.prefs, lastfmSync: e.target.value as typeof status.prefs.lastfmSync }).then(onStarted)
                  }
                >
                  <option value="off">Don't sync</option>
                  <option value="pull">Add new loves to the library (un-loves removed)</option>
                  <option value="both">Two-way: library ↔ loved tracks</option>
                </select>
              </label>
            )}
          </div>
        ))
      ) : (
        <div className="import-row">
          <div>
            <strong>Scrobbling services (Last.fm, ListenBrainz, Libre.fm, Custom)</strong>
            <div className="muted small">Connect a scrobbling account in Settings to import loved, top, or recent tracks.</div>
          </div>
        </div>
      )}

      {status?.prefs.deezer && (
        <div className="import-row column">
          <div>
            <strong>Deezer</strong>
            <div className="muted small">Profile ID or URL (profile must be public, or supply an access token)</div>
          </div>
          <div className="row gap wrap">
            <input className="input grow" placeholder="e.g. 123456789" value={deezerId} onChange={(e) => setDeezerId(e.target.value)} />
            <input className="input grow" placeholder="access token (optional)" value={deezerToken} onChange={(e) => setDeezerToken(e.target.value)} />
            <button className="btn" disabled={!deezerId.trim()} onClick={() => run(api.library.importDeezer(deezerId, deezerToken || undefined), "Deezer")}>
              Import
            </button>
          </div>
        </div>
      )}

      <div className="import-row column">
        <div>
          <strong>Other files / paste</strong>
          <div className="muted small">
            CSV (Exportify, TuneMyMusic, Soundiiz…), JSON, M3U/M3U8, plist, zip backups, YouTube links — or paste “Artist -
            Title” lines. For a Spotify playlist, export it as CSV from{" "}
            <a href="https://exportify.net/" target="_blank" rel="noreferrer">
              Exportify
            </a>{" "}
            or{" "}
            <a href="https://www.chosic.com/spotify-playlist-exporter/" target="_blank" rel="noreferrer">
              Chosic's playlist exporter
            </a>
            .
          </div>
        </div>
        {file ? (
          <div className="row gap">
            <span className="grow small">
              <strong>{file.name}</strong> <span className="muted">· {Math.max(1, Math.round(file.size / 1024))} KB</span>
            </span>
            <button className="icon-btn" aria-label="Clear file" title="Use the text box instead" onClick={() => setFile(null)}>
              <CloseIcon size={18} />
            </button>
          </div>
        ) : (
          <textarea className="input" rows={4} placeholder="Daft Punk - Get Lucky" value={text} onChange={(e) => setText(e.target.value)} />
        )}
        <div className="row gap wrap">
          <label className="btn ghost">
            Choose file…
            <input
              type="file"
              hidden
              onChange={(e) => {
                const f = e.target.files?.[0];
                e.target.value = "";
                if (f) setFile(f);
              }}
            />
          </label>
          <button
            className="btn"
            disabled={!ready}
            title={youtube ? "Adds the songs right away; each is found on YouTube the first time it plays" : "Adds the songs right away"}
            onClick={() => importOther(true)}
          >
            Import
          </button>
          {youtube && (
            <button
              className="btn ghost"
              disabled={!ready}
              title="Looks up every song on YouTube now (at the matching speed above), so unmatched ones show straight away"
              onClick={() => importOther(false)}
            >
              Complete import
            </button>
          )}
        </div>
        {youtube && (
          <div className="muted small">
            Import adds the songs straight away, and each is matched on YouTube the first time it plays. Complete import
            looks every song up now instead.
          </div>
        )}
      </div>
    </div>
  );
}

const MATCH_TABS: Record<SourceId, string> = { youtube: "YouTube", plex: "Plex", jellyfin: "Jellyfin", local: "Folder" };

function MatchSheet({
  entry,
  status,
  onClose,
  onDone,
}: {
  entry: LikedEntry;
  status: Status | null;
  onClose: () => void;
  onDone: () => void;
}) {
  const toast = useStore((s) => s.toastMsg);
  const initial = `${entry.artist} ${entry.title}`;
  const order = status?.prefs.sources?.map((p) => p.id) ?? (["plex", "jellyfin", "local", "youtube"] as SourceId[]);
  const tabs = order.filter((id) => (id === "youtube" ? youtubeOn(status) : sourceConnected(status, id)));
  const [picked, setSource] = useState<SourceId | null>(null);
  const source: SourceId | undefined = picked && tabs.includes(picked) ? picked : tabs.includes("youtube") ? "youtube" : tabs[0];
  const [q, setQ] = useState(initial);
  const [results, setResults] = useState<Track[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const keep = entry.track && !isLibraryOnlyId(entry.track.videoId) ? entry.track : null;

  const search = useCallback(async (from: SourceId | undefined, query: string) => {
    if (!from) return;
    setResults(null);
    setError(null);
    try {
      setResults(from === "youtube" ? await api.search(query) : await libraryApi(from).search(query));
    } catch (e) {
      setError((e as Error).message);
    }
  }, []);
  useEffect(() => {
    search(source, q);
  }, [entry, source, search]); // eslint-disable-line react-hooks/exhaustive-deps

  const switchTo = (s: SourceId) => {
    if (s !== "youtube" && q === initial) setQ(entry.title);
    if (s === "youtube" && q === entry.title) setQ(initial);
    setSource(s);
  };

  const use = async (t: Track) => {
    const item = libraryItem(t.videoId);
    try {
      if (item && keep) {
        await libraryApi(item.source).setMatch(keep.videoId, item.itemId);
        toast(`“${entry.title}” will play from ${SOURCE_LABELS[item.source]}`);
        onDone();
        return;
      }
      await api.library.match(entry.id, t);
      toast(item ? `Matched to “${t.title}” in ${SOURCE_LABELS[item.source]}` : `Matched to “${t.title}”`);
      loadLibraryIds();
      onDone();
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const isCurrent = (t: Track) => entry.track?.videoId === t.videoId;
  const libName = isLibrarySource(source) ? SOURCE_LABELS[source] : "";

  return (
    <Sheet onClose={onClose}>
      <h3 className="sheet-title">{entry.track ? "Change match" : "Find match"}</h3>
      <p className="small muted" style={{ margin: "0 8px 10px" }}>
        For <strong>{entry.title}</strong> by {entry.artist}
        {entry.album ? ` · ${entry.album}` : ""} ({PROVIDERS[entry.provider] ?? entry.provider})
      </p>
      {tabs.length > 1 && (
        <div className="tabs" role="tablist" style={{ margin: "0 8px 10px" }}>
          {tabs.map((s) => (
            <button key={s} role="tab" aria-selected={source === s} className={source === s ? "on" : ""} onClick={() => switchTo(s)}>
              {MATCH_TABS[s]}
            </button>
          ))}
        </div>
      )}
      {!source && (
        <p className="small muted" style={{ margin: "0 8px 10px" }}>
          Turn on YouTube or connect a library (Plex, Jellyfin or a music folder) in Settings → Audio sources to find a match.
        </p>
      )}
      {libName && (
        <p className="small muted" style={{ margin: "0 8px 10px" }}>
          {keep
            ? `Plays the ${libName} file you pick, in the order set in Settings → Audio sources. The current match stays for radio and as a fallback.`
            : `Adds the song from ${libName}. It only plays while ${libName} is reachable.`}
        </p>
      )}
      {source && (
        <form
          className="row gap"
          onSubmit={(e) => {
            e.preventDefault();
            search(source, q);
          }}
        >
          <input className="input" value={q} onChange={(e) => setQ(e.target.value)} aria-label={`Search ${MATCH_TABS[source]}`} />
          <button className="btn" type="submit">
            Search
          </button>
        </form>
      )}
      {error && <p className="error small">{error}</p>}
      {source && !results && !error && <div className="spinner" />}
      <div className="sheet-list">
        {results?.map((t) => (
          <div key={t.videoId} className={`match-row ${isCurrent(t) ? "current" : ""}`}>
            <button
              className="track-main"
              onClick={() => (isLibraryOnlyId(t.videoId) ? playTracks([t]) : playRadio(t))}
              title="Preview"
            >
              <Cover src={t.thumbnail} size={44} videoId={t.videoId} />
              <div className="track-text">
                <div className="track-title">{t.title}</div>
                <div className="track-sub">
                  {t.artist}
                  {t.album ? ` · ${t.album}` : ""} · {fmtTime(t.duration)}
                </div>
              </div>
            </button>
            {isCurrent(t) ? (
              <span className="small muted">current</span>
            ) : (
              <button className="btn small" onClick={() => use(t)}>
                Use this
              </button>
            )}
          </div>
        ))}
        {results?.length === 0 && (
          <p className="muted small">
            {libName ? `Nothing in ${libName} for that — try a shorter search (just the title).` : "No results — try a different search."}
          </p>
        )}
      </div>
    </Sheet>
  );
}

type ArtistGroup = {
  key: string;
  name: string;
  thumbnail: string | null;
  entries: LikedEntry[];
};

type AlbumGroup = {
  key: string;
  album: string;
  artist: string;
  thumbnail: string | null;
  entries: LikedEntry[];
};

type DownloadedEntry = {
  track: Track;
  downloaded: boolean;
  folder: boolean;
  bytes?: number;
};

export default function Library() {
  const [params] = useSearchParams();
  const nav = useNavigate();
  const tick = useStore((s) => s.importTick);
  const toast = useStore((s) => s.toastMsg);
  const pickPlaylist = useStore((s) => s.pickPlaylist);
  const offline = useOfflineDownloads();
  const folder = useMusicFolder();

  const [mode, setMode] = useState<LibraryMode>("songs");
  const [liked, setLikedEntries] = useState<LikedEntry[]>([]);
  const [jobs, setJobs] = useState<ImportJob[]>([]);
  const [status, setStatus] = useState<Status | null>(null);
  const [pins, setPins] = useState<PinnedItem[]>([]);
  const [provider, setProvider] = useState("");
  const [onlyUnmatched, setOnlyUnmatched] = useState(false);
  const [q, setQ] = useState("");
  const [showImport, setShowImport] = useState(false);
  const [matching, setMatching] = useState<LikedEntry | null>(null);

  // Sorting (Songs mode)
  const [sortField, setSortField] = useState<SortField>("date");
  const [sortAsc, setSortAsc] = useState(false);

  // Multi-select bulk mode (Songs mode)
  const [selectMode, setSelectMode] = useState(false);
  const [selectedIds, setSelectedIds] = useState<Set<number>>(new Set());

  // Drill-down selection for Artists / Albums modes
  const [activeArtistKey, setActiveArtistKey] = useState<string | null>(null);
  const [activeAlbumKey, setActiveAlbumKey] = useState<string | null>(null);

  const load = useCallback(() => {
    api.library
      .liked({ provider, q: mode === "songs" ? q : "", status: mode === "songs" && onlyUnmatched ? "unmatched" : undefined })
      .then(setLikedEntries)
      .catch(() => {});
    api.library.jobs().then(setJobs).catch(() => {});
  }, [provider, q, onlyUnmatched, mode]);

  const loadStatus = useCallback(() => fetchStatus().then(setStatus).catch(() => {}), []);
  const loadPins = useCallback(() => api.pins().then((r) => setPins(r.pins ?? [])).catch(() => {}), []);

  useEffect(() => {
    const t = setTimeout(load, 200);
    return () => clearTimeout(t);
  }, [load, tick]);

  useEffect(() => {
    loadStatus();
    loadPins();
    if (params.get("import")) setShowImport(true);
    const paramMode = params.get("tab") as LibraryMode | null;
    if (paramMode && ["songs", "artists", "albums", "downloaded"].includes(paramMode)) {
      setMode(paramMode);
    }
    const paramArtist = params.get("artist");
    if (paramArtist) {
      setMode("artists");
      setActiveArtistKey(paramArtist.toLowerCase());
    }
    const paramAlbum = params.get("album");
    if (paramAlbum) {
      setMode("albums");
      setActiveAlbumKey(paramAlbum.toLowerCase());
    }
  }, [params, loadStatus, loadPins]);

  const running = jobs.some((j) => j.status === "running");
  useEffect(() => {
    if (!running) return;
    const t = setInterval(load, 3000);
    return () => clearInterval(t);
  }, [running, load]);
  useEffect(() => {
    if (!running) loadLibraryIds();
  }, [running]);

  // Sorted songs
  const sortedLiked = useMemo(() => {
    const copy = [...liked];
    const dir = sortAsc ? 1 : -1;
    copy.sort((a, b) => {
      switch (sortField) {
        case "date":
          return (a.id - b.id) * dir;
        case "title":
          return (a.track?.title ?? a.title).localeCompare(b.track?.title ?? b.title, undefined, { sensitivity: "base" }) * dir;
        case "artist":
          return (a.track?.artist ?? a.artist).localeCompare(b.track?.artist ?? b.artist, undefined, { sensitivity: "base" }) * dir;
        case "duration":
          return ((a.track?.duration ?? 0) - (b.track?.duration ?? 0)) * dir;
      }
    });
    return copy;
  }, [liked, sortField, sortAsc]);

  const playable: Track[] = useMemo(() => sortedLiked.filter((l) => l.track).map((l) => l.track!), [sortedLiked]);
  const unmatched = useMemo(() => liked.filter((l) => l.status === "unmatched" || l.status === "error").length, [liked]);

  // Grouped Artists
  const artistGroups = useMemo<ArtistGroup[]>(() => {
    const map = new Map<string, ArtistGroup>();
    const needle = q.trim().toLowerCase();
    for (const l of liked) {
      const rawArtist = (l.track?.artist ?? l.artist ?? "").trim() || "Unknown artist";
      const key = rawArtist.toLowerCase();
      let g = map.get(key);
      if (!g) {
        g = { key, name: rawArtist, thumbnail: null, entries: [] };
        map.set(key, g);
      }
      if (!g.thumbnail && l.track?.thumbnail) g.thumbnail = l.track.thumbnail;
      g.entries.push(l);
    }
    const list = [...map.values()].sort((a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: "base" }));
    return needle ? list.filter((g) => g.name.toLowerCase().includes(needle)) : list;
  }, [liked, q]);

  // Grouped Albums
  const albumGroups = useMemo<AlbumGroup[]>(() => {
    const map = new Map<string, AlbumGroup>();
    const needle = q.trim().toLowerCase();
    for (const l of liked) {
      const album = (l.track?.album ?? l.album ?? "").trim() || "Singles & Other";
      const artist = (l.track?.artist ?? l.artist ?? "").trim() || "Unknown artist";
      const key = `${album.toLowerCase()}::${artist.toLowerCase()}`;
      let g = map.get(key);
      if (!g) {
        g = { key, album, artist, thumbnail: null, entries: [] };
        map.set(key, g);
      }
      if (!g.thumbnail && l.track?.thumbnail) g.thumbnail = l.track.thumbnail;
      g.entries.push(l);
    }
    const list = [...map.values()].sort((a, b) => a.album.localeCompare(b.album, undefined, { sensitivity: "base" }));
    return needle
      ? list.filter((g) => g.album.toLowerCase().includes(needle) || g.artist.toLowerCase().includes(needle))
      : list;
  }, [liked, q]);

  // Downloaded + Local Folder aggregated items
  const downloadedEntries = useMemo<DownloadedEntry[]>(() => {
    const map = new Map<string, DownloadedEntry>();
    for (const it of offline.items) {
      map.set(it.track.videoId, { track: it.track, downloaded: true, folder: false, bytes: it.bytes });
    }
    if (folder.tracks > 0) {
      const localTracks = randomFolderTracks(Math.max(folder.tracks, 2000)).sort(
        (a, b) => a.artist.localeCompare(b.artist) || a.title.localeCompare(b.title),
      );
      for (const t of localTracks) {
        const existing = map.get(t.videoId);
        if (existing) {
          existing.folder = true;
        } else {
          map.set(t.videoId, { track: t, downloaded: false, folder: true });
        }
      }
    }
    const list = [...map.values()];
    const needle = q.trim().toLowerCase();
    if (!needle) return list;
    return list.filter(
      (e) =>
        e.track.title.toLowerCase().includes(needle) ||
        e.track.artist.toLowerCase().includes(needle) ||
        (e.track.album ?? "").toLowerCase().includes(needle),
    );
  }, [offline.items, folder.tracks, q]);

  const downloadedPlayable = useMemo(() => downloadedEntries.map((e) => e.track), [downloadedEntries]);

  const activeArtist = useMemo(
    () => (activeArtistKey ? artistGroups.find((g) => g.key === activeArtistKey) ?? null : null),
    [activeArtistKey, artistGroups],
  );
  const activeAlbum = useMemo(
    () =>
      activeAlbumKey
        ? albumGroups.find((g) => g.key === activeAlbumKey || g.album.toLowerCase() === activeAlbumKey) ?? null
        : null,
    [activeAlbumKey, albumGroups],
  );

  const isPinned = (kind: string, itemId: string) => pins.some((p) => p.kind === kind && p.itemId === itemId);

  const togglePin = async (kind: string, itemId: string, title: string, subtitle?: string | null, thumbnail?: string | null) => {
    try {
      if (isPinned(kind, itemId)) {
        await api.removePin(kind, itemId);
        setPins((cur) => cur.filter((p) => !(p.kind === kind && p.itemId === itemId)));
        toast(`Unpinned “${title}”`);
      } else {
        const res = await api.addPin({ kind, itemId, title, subtitle, thumbnail });
        setPins((cur) => [res.pin, ...cur.filter((p) => !(p.kind === kind && p.itemId === itemId))]);
        toast(`Pinned “${title}”`);
      }
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const remove = async (l: LikedEntry) => {
    await api.library.remove(l.id);
    setLikedEntries((cur) => cur.filter((x) => x.id !== l.id));
    loadLibraryIds();
    toast(`Removed “${l.title}” from your library`);
  };

  const toggleSelect = (id: number) => {
    setSelectedIds((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  const selectedEntries = useMemo(
    () => sortedLiked.filter((l) => selectedIds.has(l.id)),
    [sortedLiked, selectedIds],
  );
  const selectedPlayable = useMemo(
    () => selectedEntries.filter((l) => l.track).map((l) => l.track!),
    [selectedEntries],
  );

  const bulkRemove = async () => {
    const count = selectedEntries.length;
    if (!count) return;
    if (!confirm(`Remove ${count} selected song${count === 1 ? "" : "s"} from your library?`)) return;
    try {
      await Promise.all(selectedEntries.map((l) => api.library.remove(l.id)));
      const removedSet = new Set(selectedEntries.map((l) => l.id));
      setLikedEntries((cur) => cur.filter((x) => !removedSet.has(x.id)));
      setSelectedIds(new Set());
      setSelectMode(false);
      loadLibraryIds();
      toast(`Removed ${count} song${count === 1 ? "" : "s"} from your library`);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const switchMode = (next: LibraryMode) => {
    setMode(next);
    setActiveArtistKey(null);
    setActiveAlbumKey(null);
    if (next !== "songs") {
      setSelectMode(false);
      setSelectedIds(new Set());
    }
  };

  const youtube = youtubeOn(status);

  return (
    <div className="page">
      <div className="row between wrap">
        <h1>Library</h1>
        <button className="btn ghost small" onClick={() => setShowImport((s) => !s)}>
          {showImport ? "Hide import" : "Import…"}
        </button>
      </div>

      {/* Multi-Mode Tabs */}
      <div className="library-tabs-bar">
        <div className="tabs" role="tablist" aria-label="Library sections">
          <button role="tab" aria-selected={mode === "songs"} className={mode === "songs" ? "on" : ""} onClick={() => switchMode("songs")}>
            Songs
          </button>
          <button role="tab" aria-selected={mode === "artists"} className={mode === "artists" ? "on" : ""} onClick={() => switchMode("artists")}>
            Artists
          </button>
          <button role="tab" aria-selected={mode === "albums"} className={mode === "albums" ? "on" : ""} onClick={() => switchMode("albums")}>
            Albums
          </button>
          <button
            role="tab"
            aria-selected={mode === "downloaded"}
            className={mode === "downloaded" ? "on" : ""}
            onClick={() => switchMode("downloaded")}
          >
            Downloaded{downloadedEntries.length > 0 ? ` (${downloadedEntries.length})` : ""}
          </button>
        </div>
      </div>

      {(showImport || (mode === "songs" && liked.length === 0 && !q && !provider && !onlyUnmatched)) && (
        <ImportPanel
          status={status}
          onStarted={() => {
            load();
            loadStatus();
          }}
        />
      )}
      {jobs
        .filter((j) => j.status === "running" || Date.now() / 1000 - (j.finishedAt ?? 0) < 600)
        .map((j) => (
          <JobRow key={j.id} job={j} />
        ))}

      {/* ---- SONGS MODE ---- */}
      {mode === "songs" && (
        <>
          <div className="row gap wrap">
            <input className="input grow" type="search" placeholder="Filter liked tracks" value={q} onChange={(e) => setQ(e.target.value)} />
            <select className="input" value={provider} onChange={(e) => setProvider(e.target.value)} aria-label="Filter by source">
              <option value="">All sources</option>
              {Object.entries(PROVIDERS)
                .filter(([k]) => k !== "rematch")
                .map(([k, v]) => (
                  <option key={k} value={k}>
                    {v}
                  </option>
                ))}
            </select>
            <div className="sort-picker">
              <select
                className="input"
                value={sortField}
                onChange={(e) => setSortField(e.target.value as SortField)}
                aria-label="Sort songs by"
              >
                <option value="date">Date added</option>
                <option value="title">Title</option>
                <option value="artist">Artist</option>
                <option value="duration">Duration</option>
              </select>
              <button
                className="btn ghost small"
                type="button"
                onClick={() => setSortAsc((a) => !a)}
                title={sortAsc ? "Ascending order" : "Descending order"}
                aria-label={sortAsc ? "Sort ascending" : "Sort descending"}
              >
                {sortAsc ? "↑ Asc" : "↓ Desc"}
              </button>
            </div>
            <label className="switch">
              <input type="checkbox" checked={onlyUnmatched} onChange={(e) => setOnlyUnmatched(e.target.checked)} />
              <span>Unmatched only</span>
            </label>
          </div>

          <div className="row gap wrap">
            {playable.length > 0 && (
              <>
                <button className="btn" onClick={() => playTracks(playable)}>
                  <PlayIcon size={16} /> Play {playable.length}
                </button>
                <button className="btn ghost" onClick={() => playTracks([...playable].sort(() => Math.random() - 0.5))}>
                  <ShuffleIcon size={16} /> Shuffle
                </button>
                <button className="btn ghost" onClick={() => enqueue(playable, "end")}>
                  <QueueIcon size={16} /> Queue all
                </button>
              </>
            )}
            {sortedLiked.length > 0 && (
              <button
                className={`btn ghost ${selectMode ? "on" : ""}`}
                onClick={() => {
                  setSelectMode((s) => {
                    if (s) setSelectedIds(new Set());
                    return !s;
                  });
                }}
              >
                {selectMode ? "Done" : "Select"}
              </button>
            )}
            {selectMode && sortedLiked.length > 0 && (
              <button
                className="btn ghost small"
                onClick={() => {
                  if (selectedIds.size === sortedLiked.length) setSelectedIds(new Set());
                  else setSelectedIds(new Set(sortedLiked.map((l) => l.id)));
                }}
              >
                {selectedIds.size === sortedLiked.length ? "Deselect All" : "Select All"}
              </button>
            )}
            {unmatched > 0 && (
              <button
                className="btn ghost"
                disabled={running}
                title="Search again for tracks that didn't match (including ones whose lookup failed)"
                onClick={() =>
                  api.library
                    .rematch()
                    .then(() => {
                      toast(`Retrying ${unmatched} unmatched tracks`);
                      load();
                    })
                    .catch((e) => toast(e.message))
                }
              >
                <MatchIcon size={16} /> Retry unmatched ({unmatched})
              </button>
            )}
          </div>

          <div className="track-list">
            {sortedLiked.map((l) =>
              l.track ? (
                <TrackRow
                  key={l.id}
                  track={l.track}
                  onPlay={() => (selectMode ? toggleSelect(l.id) : playTracks(playable, playable.indexOf(l.track!)))}
                  leading={
                    selectMode ? (
                      <input
                        type="checkbox"
                        className="bulk-check"
                        checked={selectedIds.has(l.id)}
                        onChange={() => toggleSelect(l.id)}
                        aria-label={`Select ${l.title}`}
                      />
                    ) : undefined
                  }
                  trailing={
                    !selectMode ? (
                      <>
                        <span
                          className="provider-tag"
                          title={
                            l.status === "manual"
                              ? "Matched by you"
                              : l.status === "deferred"
                                ? "Found on YouTube the first time it plays"
                                : undefined
                          }
                        >
                          {PROVIDERS[l.provider] ?? l.provider}
                          {l.status === "manual" ? " · ✓" : l.status === "deferred" ? " · on play" : ""}
                        </span>
                        <button className="icon-btn" aria-label="Change match" title="Change match" onClick={() => setMatching(l)}>
                          <MatchIcon size={18} />
                        </button>
                      </>
                    ) : undefined
                  }
                />
              ) : (
                <div key={l.id} className="track-row unmatched">
                  {selectMode && (
                    <input
                      type="checkbox"
                      className="bulk-check"
                      checked={selectedIds.has(l.id)}
                      onChange={() => toggleSelect(l.id)}
                      aria-label={`Select ${l.title}`}
                    />
                  )}
                  <div className="track-main" onClick={() => selectMode && toggleSelect(l.id)}>
                    <div className="track-text">
                      <div className="track-title">{l.title}</div>
                      <div className="track-sub">
                        {l.artist} ·{" "}
                        <span className="error">{l.status === "error" ? "lookup failed — retry" : "no match found"}</span>
                      </div>
                    </div>
                  </div>
                  <span className="provider-tag">{PROVIDERS[l.provider] ?? l.provider}</span>
                  {!selectMode && (
                    <>
                      <button className="btn small ghost" onClick={() => setMatching(l)}>
                        Find match
                      </button>
                      <button className="icon-btn" aria-label="Remove from library" title="Remove from library" onClick={() => remove(l)}>
                        <CloseIcon size={18} />
                      </button>
                    </>
                  )}
                </div>
              ),
            )}
          </div>

          {selectMode && selectedIds.size > 0 && (
            <div className="bulk-bar" role="region" aria-label="Bulk actions">
              <strong className="bulk-count">{selectedIds.size} selected</strong>
              <div className="row gap wrap">
                <button
                  className="btn ghost small"
                  disabled={!selectedPlayable.length}
                  onClick={() => {
                    enqueue(selectedPlayable, "next");
                    toast(`Playing ${selectedPlayable.length} next`);
                  }}
                >
                  <PlayNextIcon size={15} /> Play Next
                </button>
                <button
                  className="btn ghost small"
                  disabled={!selectedPlayable.length}
                  onClick={() => {
                    enqueue(selectedPlayable, "end");
                    toast(`Added ${selectedPlayable.length} to queue`);
                  }}
                >
                  <QueueIcon size={15} /> Add to Queue
                </button>
                <button
                  className="btn ghost small"
                  disabled={!selectedPlayable.length}
                  onClick={() => pickPlaylist(selectedPlayable)}
                >
                  <ListIcon size={15} /> Add to Playlist
                </button>
                <button className="btn ghost small danger" onClick={bulkRemove}>
                  <TrashIcon size={15} /> Remove
                </button>
              </div>
            </div>
          )}
        </>
      )}

      {/* ---- ARTISTS MODE ---- */}
      {mode === "artists" && (
        activeArtist ? (
          <div className="library-detail">
            <button className="btn ghost small" onClick={() => setActiveArtistKey(null)}>
              <BackIcon size={16} /> All Artists
            </button>
            <div className="collection-head">
              <Cover src={activeArtist.thumbnail} size={112} round />
              <div>
                <h1>{activeArtist.name}</h1>
                <p className="muted">
                  {activeArtist.entries.length} liked song{activeArtist.entries.length === 1 ? "" : "s"}
                </p>
              </div>
            </div>
            <div className="row gap wrap">
              {(() => {
                const tracks = activeArtist.entries.filter((e) => e.track).map((e) => e.track!);
                const pinned = isPinned("artist", activeArtist.name);
                return (
                  <>
                    <button className="btn" disabled={!tracks.length} onClick={() => playTracks(tracks)}>
                      <PlayIcon size={16} /> Play
                    </button>
                    <button
                      className="btn ghost"
                      disabled={!tracks.length}
                      onClick={() => playTracks([...tracks].sort(() => Math.random() - 0.5))}
                    >
                      <ShuffleIcon size={16} /> Shuffle
                    </button>
                    <button
                      className={`btn ghost ${pinned ? "on" : ""}`}
                      onClick={() =>
                        togglePin(
                          "artist",
                          activeArtist.name,
                          activeArtist.name,
                          `${activeArtist.entries.length} tracks`,
                          activeArtist.thumbnail,
                        )
                      }
                    >
                      {pinned ? "Pinned" : "Pin"}
                    </button>
                    {youtube && (
                      <button className="btn ghost" onClick={() => nav(artistLink(activeArtist.name))}>
                        Open Artist Page
                      </button>
                    )}
                  </>
                );
              })()}
            </div>
            <div className="track-list">
              {(() => {
                const tracks = activeArtist.entries.filter((e) => e.track).map((e) => e.track!);
                return activeArtist.entries.map((l) =>
                  l.track ? (
                    <TrackRow key={l.id} track={l.track} onPlay={() => playTracks(tracks, tracks.indexOf(l.track!))} />
                  ) : (
                    <div key={l.id} className="track-row unmatched">
                      <div className="track-main">
                        <div className="track-text">
                          <div className="track-title">{l.title}</div>
                          <div className="track-sub">{l.artist} · unmatched</div>
                        </div>
                      </div>
                      <button className="btn small ghost" onClick={() => setMatching(l)}>
                        Find match
                      </button>
                    </div>
                  ),
                );
              })()}
            </div>
          </div>
        ) : (
          <>
            <div className="row gap wrap">
              <input className="input grow" type="search" placeholder="Filter artists" value={q} onChange={(e) => setQ(e.target.value)} />
            </div>
            <div className="grid">
              {artistGroups.map((g) => (
                <button key={g.key} className="card-btn library-group-card" onClick={() => setActiveArtistKey(g.key)}>
                  <Cover src={g.thumbnail} size={148} round />
                  <div className="card-title center">{g.name}</div>
                  <div className="card-sub center">
                    {g.entries.length} song{g.entries.length === 1 ? "" : "s"}
                  </div>
                </button>
              ))}
            </div>
            {artistGroups.length === 0 && <p className="muted">No artists in your library yet.</p>}
          </>
        )
      )}

      {/* ---- ALBUMS MODE ---- */}
      {mode === "albums" && (
        activeAlbum ? (
          <div className="library-detail">
            <button className="btn ghost small" onClick={() => setActiveAlbumKey(null)}>
              <BackIcon size={16} /> All Albums
            </button>
            <div className="collection-head">
              <Cover src={activeAlbum.thumbnail} size={112} />
              <div>
                <h1>{activeAlbum.album}</h1>
                <p className="muted">
                  {activeAlbum.artist} · {activeAlbum.entries.length} song{activeAlbum.entries.length === 1 ? "" : "s"}
                </p>
              </div>
            </div>
            <div className="row gap wrap">
              {(() => {
                const tracks = activeAlbum.entries.filter((e) => e.track).map((e) => e.track!);
                const pinId = `album::${activeAlbum.key}`;
                const pinned = isPinned("album", pinId);
                return (
                  <>
                    <button className="btn" disabled={!tracks.length} onClick={() => playTracks(tracks)}>
                      <PlayIcon size={16} /> Play
                    </button>
                    <button
                      className="btn ghost"
                      disabled={!tracks.length}
                      onClick={() => playTracks([...tracks].sort(() => Math.random() - 0.5))}
                    >
                      <ShuffleIcon size={16} /> Shuffle
                    </button>
                    <button
                      className={`btn ghost ${pinned ? "on" : ""}`}
                      onClick={() =>
                        togglePin("album", pinId, activeAlbum.album, activeAlbum.artist, activeAlbum.thumbnail)
                      }
                    >
                      {pinned ? "Pinned" : "Pin"}
                    </button>
                  </>
                );
              })()}
            </div>
            <div className="track-list">
              {(() => {
                const tracks = activeAlbum.entries.filter((e) => e.track).map((e) => e.track!);
                return activeAlbum.entries.map((l) =>
                  l.track ? (
                    <TrackRow key={l.id} track={l.track} onPlay={() => playTracks(tracks, tracks.indexOf(l.track!))} />
                  ) : (
                    <div key={l.id} className="track-row unmatched">
                      <div className="track-main">
                        <div className="track-text">
                          <div className="track-title">{l.title}</div>
                          <div className="track-sub">{l.artist} · unmatched</div>
                        </div>
                      </div>
                      <button className="btn small ghost" onClick={() => setMatching(l)}>
                        Find match
                      </button>
                    </div>
                  ),
                );
              })()}
            </div>
          </div>
        ) : (
          <>
            <div className="row gap wrap">
              <input className="input grow" type="search" placeholder="Filter albums" value={q} onChange={(e) => setQ(e.target.value)} />
            </div>
            <div className="grid">
              {albumGroups.map((g) => (
                <button key={g.key} className="card-btn library-group-card" onClick={() => setActiveAlbumKey(g.key)}>
                  <Cover src={g.thumbnail} size={148} />
                  <div className="card-title">{g.album}</div>
                  <div className="card-sub">
                    {g.artist} · {g.entries.length} song{g.entries.length === 1 ? "" : "s"}
                  </div>
                </button>
              ))}
            </div>
            {albumGroups.length === 0 && <p className="muted">No albums in your library yet.</p>}
          </>
        )
      )}

      {/* ---- DOWNLOADED MODE ---- */}
      {mode === "downloaded" && (
        <>
          <div className="row gap wrap">
            <input className="input grow" type="search" placeholder="Filter downloaded & local tracks" value={q} onChange={(e) => setQ(e.target.value)} />
          </div>
          <div className="row gap wrap">
            {downloadedPlayable.length > 0 && (
              <>
                <button className="btn" onClick={() => playTracks(downloadedPlayable)}>
                  <PlayIcon size={16} /> Play {downloadedPlayable.length}
                </button>
                <button
                  className="btn ghost"
                  onClick={() => playTracks([...downloadedPlayable].sort(() => Math.random() - 0.5))}
                >
                  <ShuffleIcon size={16} /> Shuffle
                </button>
                <button className="btn ghost" onClick={() => enqueue(downloadedPlayable, "end")}>
                  <QueueIcon size={16} /> Queue all
                </button>
              </>
            )}
            <span className="muted small">
              {offline.downloadedCount} downloaded ({formatBytes(offline.totalBytes)})
              {folder.tracks > 0 ? ` · ${folder.tracks} in music folder` : ""}
            </span>
          </div>
          {downloadedEntries.length === 0 ? (
            <p className="muted">
              No downloaded or local tracks yet. Use ⋯ → “Download for offline” on any track, or connect a Music folder in
              Settings.
            </p>
          ) : (
            <div className="track-list">
              {downloadedEntries.map((item, idx) => (
                <TrackRow
                  key={`${item.track.videoId}-${idx}`}
                  track={item.track}
                  onPlay={() => playTracks(downloadedPlayable, idx)}
                  trailing={
                    <div className="row gap">
                      {item.downloaded && (
                        <span className="badge cache" title={item.bytes ? formatBytes(item.bytes) : undefined}>
                          Downloaded
                        </span>
                      )}
                      {item.folder && <span className="badge local">Folder</span>}
                      {item.downloaded && (
                        <button
                          className="icon-btn"
                          aria-label="Remove download"
                          title="Remove offline download"
                          onClick={async () => {
                            await removeDownload(item.track.videoId);
                            toast(`Removed offline copy of “${item.track.title}”`);
                          }}
                        >
                          <TrashIcon size={16} />
                        </button>
                      )}
                    </div>
                  }
                />
              ))}
            </div>
          )}
        </>
      )}

      {matching && (
        <MatchSheet
          entry={matching}
          status={status}
          onClose={() => setMatching(null)}
          onDone={() => {
            setMatching(null);
            load();
          }}
        />
      )}
    </div>
  );
}
