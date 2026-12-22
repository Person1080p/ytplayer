import { useCallback, useEffect, useMemo, useState } from "react";
import { Link, useNavigate, useParams } from "react-router-dom";
import {
  api,
  streamUrl,
  type LinkedPlaylist,
  type PinnedItem,
  type Playlist,
  type PlaylistFolder,
  type PlaylistSummary,
  type RemoteScrobblePlaylist,
  type SavedScrobblePlaylistSummary,
  type ScrobbleTargetStatus,
  type SpotifyPlaylist,
  type SpotifySummary,
  type Track,
} from "../lib/api";
import { enqueue, playTracks } from "../lib/player";
import { useStore } from "../lib/store";
import { useYoutubeOn } from "../lib/serverStatus";
import {
  BackIcon,
  ChevronDown,
  ChevronUp,
  CloseIcon,
  DragIcon,
  LinkIcon,
  ListIcon,
  PlayIcon,
  PlayNextIcon,
  PlusIcon,
  QueueIcon,
  ShuffleIcon,
  TrashIcon,
} from "../components/Icons";
import { Sheet } from "../components/Sheets";
import { Cover, TrackList, TrackRow } from "../components/TrackRow";
import { downloadCollection, isOfflineStorageSupported } from "../lib/offlineDownloads";
import { playlistShareUrl, shareItem } from "../lib/share";

function parseYoutubeCollectionId(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  try {
    const url = new URL(trimmed.startsWith("http") ? trimmed : `https://${trimmed}`);
    const list = url.searchParams.get("list");
    if (list) return list.trim();
    const browseMatch = url.pathname.match(/\/browse\/([^/?#]+)/);
    if (browseMatch?.[1]) return decodeURIComponent(browseMatch[1]);
    const plMatch = url.pathname.match(/\/playlist\/([^/?#]+)/);
    if (plMatch?.[1]) return decodeURIComponent(plMatch[1]);
  } catch {
    /* not a URL; check raw id */
  }
  if (/^(PL|OLAK|MPRE|VL|RDCLAK|UU|LL|FL)[A-Za-z0-9_-]{8,}$/.test(trimmed)) return trimmed;
  return null;
}

function pinLink(p: PinnedItem): string {
  switch (p.kind) {
    case "playlist":
      return `/playlists/${encodeURIComponent(p.itemId)}`;
    case "scrobble_playlist":
    case "scrobble-playlist":
      return `/scrobble-playlist/${encodeURIComponent(p.itemId)}`;
    case "spotify":
      return `/spotify/${encodeURIComponent(p.itemId)}`;
    case "artist":
      return p.itemId.startsWith("UC")
        ? `/artist/${encodeURIComponent(p.itemId)}`
        : `/artist?name=${encodeURIComponent(p.title)}`;
    case "album":
      if (/^(MPRE|OLAK|PL|VL)/.test(p.itemId)) {
        return `/collection/${encodeURIComponent(p.itemId)}?title=${encodeURIComponent(p.title)}`;
      }
      return `/library?album=${encodeURIComponent(p.title)}`;
    default:
      return `/collection/${encodeURIComponent(p.itemId)}?title=${encodeURIComponent(p.title)}`;
  }
}

async function resizeCoverImage(file: File, maxSize = 1000): Promise<string> {
  const dataUrl = await new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(new Error("Couldn't read image file"));
    reader.readAsDataURL(file);
  });
  const img = await new Promise<HTMLImageElement>((resolve, reject) => {
    const el = new Image();
    el.onload = () => resolve(el);
    el.onerror = () => reject(new Error("Invalid image file"));
    el.src = dataUrl;
  });
  const scale = Math.min(1, maxSize / Math.max(img.width, img.height));
  const w = Math.max(1, Math.round(img.width * scale));
  const h = Math.max(1, Math.round(img.height * scale));
  const canvas = document.createElement("canvas");
  canvas.width = w;
  canvas.height = h;
  const ctx = canvas.getContext("2d");
  if (!ctx) throw new Error("Canvas unavailable");
  ctx.drawImage(img, 0, 0, w, h);
  return canvas.toDataURL("image/jpeg", 0.85);
}

function ScrobblePlaylistsBrowserModal({
  saved,
  onSaved,
  onClose,
}: {
  saved: SavedScrobblePlaylistSummary[];
  onSaved: () => void;
  onClose: () => void;
}) {
  const toast = useStore((s) => s.toastMsg);
  const [targets, setTargets] = useState<ScrobbleTargetStatus[]>([]);
  const [activeId, setActiveId] = useState<string>("");
  const [remote, setRemote] = useState<RemoteScrobblePlaylist[] | null>(null);
  const [loading, setLoading] = useState(false);
  const [savingId, setSavingId] = useState<string | null>(null);
  const [lbUrl, setLbUrl] = useState("");
  const [importingLb, setImportingLb] = useState(false);

  useEffect(() => {
    api
      .scrobbleTargets()
      .then((res) => {
        const connected = (res.targets ?? []).filter((t) => t.connected);
        setTargets(connected);
        if (connected.length > 0) setActiveId((cur) => cur || connected[0].id);
      })
      .catch((e) => toast((e as Error).message));
  }, [toast]);

  useEffect(() => {
    if (!activeId) return;
    setLoading(true);
    setRemote(null);
    api
      .browseScrobblePlaylists(activeId)
      .then((r) => setRemote(r.playlists ?? []))
      .catch((e) => {
        toast((e as Error).message);
        setRemote([]);
      })
      .finally(() => setLoading(false));
  }, [activeId, toast]);

  const savedKeys = useMemo(
    () => new Set(saved.map((s) => `${s.targetId}:${s.sourceId}`)),
    [saved],
  );

  const saveRemote = async (pl: RemoteScrobblePlaylist) => {
    if (!activeId) return;
    setSavingId(pl.sourceId);
    try {
      await api.saveScrobblePlaylist({
        targetId: activeId,
        sourceId: pl.sourceId,
        title: pl.title,
        subtitle: pl.subtitle ?? undefined,
      });
      toast(`Saved “${pl.title}”`);
      onSaved();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setSavingId(null);
    }
  };

  const importListenBrainzUrl = async () => {
    const val = lbUrl.trim();
    if (!val) return;
    setImportingLb(true);
    try {
      const detail = await api.saveScrobblePlaylist({ targetId: "listenbrainz", url: val });
      setLbUrl("");
      toast(`Imported “${detail.title}” (${detail.tracks.length} tracks)`);
      onSaved();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setImportingLb(false);
    }
  };

  return (
    <Sheet onClose={onClose}>
      <h3 className="sheet-title">Browse scrobble playlists</h3>
      {targets.length === 0 ? (
        <p className="muted small" style={{ margin: "0 8px 12px" }}>
          No scrobbling accounts connected yet. Connect Last.fm, ListenBrainz, Libre.fm or a custom server in Settings.
        </p>
      ) : (
        <>
          <div className="tabs" role="tablist" style={{ margin: "0 8px 12px" }}>
            {targets.map((t) => (
              <button
                key={t.id}
                role="tab"
                aria-selected={activeId === t.id}
                className={activeId === t.id ? "on" : ""}
                onClick={() => setActiveId(t.id)}
              >
                {t.name}
              </button>
            ))}
          </div>
          {loading && <div className="spinner" />}
          {!loading && remote && (
            <div className="sheet-list">
              {remote.map((pl) => {
                const isSaved = savedKeys.has(`${activeId}:${pl.sourceId}`);
                return (
                  <div key={pl.sourceId} className="match-row">
                    <div className="track-main">
                      <div className="track-text">
                        <div className="track-title">{pl.title}</div>
                        <div className="track-sub">
                          {pl.subtitle || (pl.kind === "jspf" ? "ListenBrainz mix" : "Smart playlist")}
                          {pl.trackCount != null ? ` · ${pl.trackCount} tracks` : ""}
                        </div>
                      </div>
                    </div>
                    <button
                      className={`btn small ${isSaved ? "ghost" : ""}`}
                      disabled={isSaved || savingId === pl.sourceId}
                      onClick={() => saveRemote(pl)}
                    >
                      {isSaved ? "Saved" : savingId === pl.sourceId ? "Saving…" : "Save"}
                    </button>
                  </div>
                );
              })}
              {remote.length === 0 && (
                <p className="muted small" style={{ margin: "8px" }}>
                  No playlists available for this service yet.
                </p>
              )}
            </div>
          )}
        </>
      )}

      <div className="subsection" style={{ margin: "14px 8px 4px" }}>
        <strong className="small">Import ListenBrainz playlist by URL / UUID</strong>
        <form
          className="row gap"
          onSubmit={(e) => {
            e.preventDefault();
            importListenBrainzUrl();
          }}
        >
          <input
            className="input grow"
            placeholder="https://listenbrainz.org/playlist/... or UUID"
            value={lbUrl}
            onChange={(e) => setLbUrl(e.target.value)}
            aria-label="ListenBrainz playlist URL or UUID"
          />
          <button className="btn small" type="submit" disabled={importingLb || !lbUrl.trim()}>
            {importingLb ? "Importing…" : "Import"}
          </button>
        </form>
      </div>
    </Sheet>
  );
}

export function PlaylistsPage() {
  const [lists, setLists] = useState<PlaylistSummary[] | null>(null);
  const [linked, setLinked] = useState<LinkedPlaylist[]>([]);
  const [folders, setFolders] = useState<PlaylistFolder[]>([]);
  const [pins, setPins] = useState<PinnedItem[]>([]);
  const [scrobbleLists, setScrobbleLists] = useState<SavedScrobblePlaylistSummary[]>([]);
  const [name, setName] = useState("");
  const [newFolderOpen, setNewFolderOpen] = useState(false);
  const [newFolderName, setNewFolderName] = useState("");
  const [collapsed, setCollapsed] = useState<Record<number, boolean>>({});
  const [ytInput, setYtInput] = useState("");
  const [ytBusy, setYtBusy] = useState(false);
  const [browserOpen, setBrowserOpen] = useState(false);

  const queue = useStore((s) => s.queue);
  const toast = useStore((s) => s.toastMsg);
  const youtube = useYoutubeOn();

  const load = useCallback(() => {
    api.playlists.list().then(setLists).catch((e) => toast(e.message));
    api.playlists.linked().then(setLinked).catch(() => {});
    api.playlistFolders().then((r) => setFolders(r.folders ?? [])).catch(() => {});
    api.pins().then((r) => setPins(r.pins ?? [])).catch(() => {});
    api.scrobblePlaylists().then((r) => setScrobbleLists(r.playlists ?? [])).catch(() => {});
  }, [toast]);

  useEffect(() => {
    load();
  }, [load]);

  const unlink = async (p: LinkedPlaylist) => {
    await api.playlists.unlink(p.id);
    setLinked((cur) => cur.filter((x) => x.id !== p.id));
    toast(`Removed “${p.title}” from Playlists`);
  };

  const unpin = async (p: PinnedItem) => {
    await api.removePin(p.kind, p.itemId);
    setPins((cur) => cur.filter((x) => !(x.kind === p.kind && x.itemId === p.itemId)));
    toast(`Unpinned “${p.title}”`);
  };

  const create = async (fromQueue: boolean) => {
    const n = name.trim() || (fromQueue ? `Queue ${new Date().toLocaleDateString()}` : "");
    if (!n) return;
    await api.playlists.create(n, fromQueue ? (queue?.items ?? []).map((i) => i.track) : []);
    setName("");
    load();
  };

  const createFolder = async () => {
    const n = newFolderName.trim();
    if (!n) return;
    try {
      await api.createPlaylistFolder(n);
      setNewFolderName("");
      setNewFolderOpen(false);
      toast(`Created folder “${n}”`);
      load();
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const renameFolder = async (f: PlaylistFolder) => {
    const next = prompt("Rename folder", f.name)?.trim();
    if (!next || next === f.name) return;
    try {
      await api.updatePlaylistFolder(f.id, { name: next });
      toast(`Renamed folder to “${next}”`);
      load();
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const deleteFolder = async (f: PlaylistFolder) => {
    if (!confirm(`Delete folder “${f.name}”? Playlists inside will move to Unfiled.`)) return;
    try {
      await api.deletePlaylistFolder(f.id);
      toast(`Deleted folder “${f.name}”`);
      load();
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const linkYoutube = async () => {
    const id = parseYoutubeCollectionId(ytInput);
    if (!id) {
      toast("Paste a YouTube Music playlist or album URL or ID");
      return;
    }
    setYtBusy(true);
    try {
      let title = id;
      let subtitle: string | null = id.startsWith("MPRE") ? "Album" : "Playlist";
      let thumbnail: string | null = null;
      try {
        const info = await api.playlistInfo(id);
        if (info.title) title = info.title;
        if (info.artist) subtitle = info.artist;
        if (info.thumbnail) thumbnail = info.thumbnail;
      } catch {
        /* fallback to raw id */
      }
      await api.playlists.link({ id, title, subtitle, thumbnail });
      setYtInput("");
      toast(`Linked “${title}”`);
      load();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setYtBusy(false);
    }
  };

  const removeScrobblePlaylist = async (p: SavedScrobblePlaylistSummary) => {
    try {
      await api.deleteScrobblePlaylist(p.id);
      setScrobbleLists((cur) => cur.filter((x) => x.id !== p.id));
      toast(`Removed “${p.title}”`);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const folderIds = useMemo(() => new Set(folders.map((f) => f.id)), [folders]);
  const unfiled = useMemo(
    () => (lists ?? []).filter((p) => p.folderId == null || !folderIds.has(p.folderId)),
    [lists, folderIds],
  );

  const renderPlaylistCard = (p: PlaylistSummary) => (
    <Link key={p.id} to={`/playlists/${p.id}`} className="card-btn">
      <Cover src={p.customCover || p.thumbnail} size={148} />
      <div className="card-title">{p.name}</div>
      <div className="card-sub">{p.count} tracks</div>
    </Link>
  );

  return (
    <div className="page">
      <div className="row between wrap">
        <h1>Playlists</h1>
        <button className="btn ghost small" onClick={() => setNewFolderOpen((o) => !o)}>
          <PlusIcon size={15} /> New folder
        </button>
      </div>

      {/* Pinned Section */}
      {pins.length > 0 && (
        <section className="shelf pinned-section">
          <div className="shelf-head">
            <h2>Pinned</h2>
          </div>
          <div className="shelf-scroll">
            {pins.map((p) => (
              <div key={`${p.kind}:${p.itemId}`} className="card linked-card">
                <Link to={pinLink(p)} className="card-btn">
                  <Cover src={p.thumbnail} size={148} round={p.kind === "artist"} />
                  <div className={`card-title ${p.kind === "artist" ? "center" : ""}`}>{p.title}</div>
                  <div className={`card-sub ${p.kind === "artist" ? "center" : ""}`}>{p.subtitle || p.kind}</div>
                </Link>
                <button
                  className="icon-btn linked-remove"
                  aria-label={`Unpin ${p.title}`}
                  title="Unpin"
                  onClick={() => unpin(p)}
                >
                  <CloseIcon size={16} />
                </button>
              </div>
            ))}
          </div>
        </section>
      )}

      {/* New folder inline bar */}
      {newFolderOpen && (
        <form
          className="row gap wrap panel"
          onSubmit={(e) => {
            e.preventDefault();
            createFolder();
          }}
        >
          <input
            className="input grow"
            placeholder="Folder name (e.g. Workout, Chill)"
            value={newFolderName}
            onChange={(e) => setNewFolderName(e.target.value)}
            autoFocus
          />
          <button className="btn small" type="submit" disabled={!newFolderName.trim()}>
            Create folder
          </button>
          <button className="btn ghost small" type="button" onClick={() => setNewFolderOpen(false)}>
            Cancel
          </button>
        </form>
      )}

      {/* Create playlist form */}
      <form
        className="row gap wrap"
        onSubmit={(e) => {
          e.preventDefault();
          create(false);
        }}
      >
        <input className="input grow" placeholder="New playlist" value={name} onChange={(e) => setName(e.target.value)} />
        <button className="btn" type="submit" disabled={!name.trim()}>
          <PlusIcon size={16} /> Create
        </button>
        <button className="btn ghost" type="button" onClick={() => create(true)} disabled={!queue?.items.length}>
          Save current queue
        </button>
      </form>

      {!lists && <div className="spinner" />}

      {/* Playlist Folders */}
      {lists && folders.length > 0 && (
        <div className="playlist-folders">
          {folders.map((f) => {
            const items = lists.filter((p) => p.folderId === f.id);
            const isCollapsed = !!collapsed[f.id];
            return (
              <section key={f.id} className="folder-section">
                <div className="folder-head">
                  <button
                    className="folder-toggle"
                    onClick={() => setCollapsed((c) => ({ ...c, [f.id]: !c[f.id] }))}
                    aria-expanded={!isCollapsed}
                  >
                    {isCollapsed ? <ChevronDown size={18} /> : <ChevronUp size={18} />}
                    <strong>{f.name}</strong>
                    <span className="pill">{items.length}</span>
                  </button>
                  <div className="row gap">
                    <button className="btn ghost small" onClick={() => renameFolder(f)}>
                      Rename
                    </button>
                    <button className="btn ghost small danger" onClick={() => deleteFolder(f)}>
                      Delete
                    </button>
                  </div>
                </div>
                {!isCollapsed && (
                  items.length > 0 ? (
                    <div className="grid">{items.map(renderPlaylistCard)}</div>
                  ) : (
                    <p className="muted small" style={{ marginTop: 8 }}>
                      Empty folder. Open any playlist and click Edit to move it here.
                    </p>
                  )
                )}
              </section>
            );
          })}
        </div>
      )}

      {/* Unfiled (or flat list when no folders exist) */}
      {lists && (
        folders.length > 0 ? (
          unfiled.length > 0 && (
            <section className="folder-section">
              <div className="folder-head">
                <strong>Unfiled</strong>
                <span className="pill">{unfiled.length}</span>
              </div>
              <div className="grid">{unfiled.map(renderPlaylistCard)}</div>
            </section>
          )
        ) : (
          <div className="grid">{lists.map(renderPlaylistCard)}</div>
        )
      )}

      {lists?.length === 0 && <p className="muted">No playlists yet. Use ⋯ → “Add to playlist” on any track.</p>}

      {/* Linked YouTube Music Playlists */}
      {!youtube && linked.length > 0 && (
        <p className="small muted">
          Your {linked.length} linked YouTube Music playlist{linked.length === 1 ? " is" : "s are"} hidden while YouTube is off
          (Settings → Audio sources).
        </p>
      )}
      {youtube && (
        <section className="shelf">
          <div className="shelf-head">
            <h2>From YouTube Music</h2>
          </div>
          <form
            className="row gap wrap"
            style={{ marginBottom: 8 }}
            onSubmit={(e) => {
              e.preventDefault();
              linkYoutube();
            }}
          >
            <input
              className="input grow"
              placeholder="Paste a YouTube Music playlist or album URL / ID"
              value={ytInput}
              onChange={(e) => setYtInput(e.target.value)}
              aria-label="YouTube Music playlist or album link"
            />
            <button className="btn" type="submit" disabled={ytBusy || !ytInput.trim()}>
              <LinkIcon size={15} /> {ytBusy ? "Linking…" : "Link YouTube playlist"}
            </button>
          </form>
          <p className="small muted">Linked playlists and albums open live from YouTube Music, so they stay up to date.</p>
          {linked.length > 0 && (
            <div className="grid">
              {linked.map((p) => (
                <div key={p.id} className="linked-card">
                  <Link to={`/collection/${encodeURIComponent(p.id)}?title=${encodeURIComponent(p.title)}`} className="card-btn">
                    <Cover src={p.thumbnail} size={148} />
                    <div className="card-title">{p.title}</div>
                    <div className="card-sub">{p.subtitle || (p.id.startsWith("MPRE") ? "Album" : "Playlist")}</div>
                  </Link>
                  <button
                    className="icon-btn linked-remove"
                    aria-label={`Remove ${p.title} from Playlists`}
                    title="Remove from Playlists"
                    onClick={() => unlink(p)}
                  >
                    <CloseIcon size={16} />
                  </button>
                </div>
              ))}
            </div>
          )}
        </section>
      )}

      {/* Scrobble Playlists Section */}
      <section className="shelf">
        <div className="shelf-head">
          <h2>Scrobble playlists</h2>
          <button className="btn ghost small" onClick={() => setBrowserOpen(true)}>
            Browse scrobble playlists
          </button>
        </div>
        <p className="small muted">
          Smart mixes and JSPF playlists from Last.fm, ListenBrainz, Libre.fm, or custom scrobblers.
        </p>
        {scrobbleLists.length > 0 ? (
          <div className="grid">
            {scrobbleLists.map((p) => (
              <div key={p.id} className="linked-card">
                <Link to={`/scrobble-playlist/${encodeURIComponent(p.id)}`} className="card-btn">
                  <Cover src={null} size={148} />
                  <div className="card-title">{p.title}</div>
                  <div className="card-sub">
                    {p.count} tracks{p.subtitle ? ` · ${p.subtitle}` : ` · ${p.targetId}`}
                  </div>
                </Link>
                <button
                  className="icon-btn linked-remove"
                  aria-label={`Remove ${p.title}`}
                  title="Remove"
                  onClick={() => removeScrobblePlaylist(p)}
                >
                  <CloseIcon size={16} />
                </button>
              </div>
            ))}
          </div>
        ) : (
          <p className="small muted">
            No scrobble playlists saved yet. Click “Browse scrobble playlists” to explore mixes or import a ListenBrainz
            playlist.
          </p>
        )}
      </section>

      <SpotifySection />

      {browserOpen && (
        <ScrobblePlaylistsBrowserModal
          saved={scrobbleLists}
          onSaved={load}
          onClose={() => setBrowserOpen(false)}
        />
      )}
    </div>
  );
}

const CHOSIC_EXPORTER = "https://www.chosic.com/spotify-playlist-exporter/";

function copyText(text: string): boolean {
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.setAttribute("readonly", "");
  ta.style.position = "fixed";
  ta.style.opacity = "0";
  document.body.appendChild(ta);
  ta.select();
  let ok = false;
  try {
    ok = document.execCommand("copy");
  } catch {
    ok = false;
  }
  ta.remove();
  if (!ok) navigator.clipboard?.writeText(text).catch(() => {});
  return ok || !!navigator.clipboard;
}

function ago(at: number) {
  const s = Math.max(0, Date.now() / 1000 - at);
  if (s < 90) return "just now";
  if (s < 3600) return `${Math.round(s / 60)} min ago`;
  if (s < 86400 * 2) return `${Math.round(s / 3600)} h ago`;
  return `${Math.round(s / 86400)} days ago`;
}

function SpotifySection() {
  const nav = useNavigate();
  const toast = useStore((s) => s.toastMsg);
  const [lists, setLists] = useState<SpotifySummary[]>([]);
  const [url, setUrl] = useState("");
  const [busy, setBusy] = useState(false);
  useEffect(() => {
    api.playlists.spotify().then(setLists).catch(() => {});
  }, []);

  const importIt = async () => {
    if (!url.trim()) return;
    setBusy(true);
    try {
      const p = await api.playlists.spotifyImport(url.trim());
      setUrl("");
      toast(`Imported “${p.name}” (${p.tracks.length} songs)`);
      nav(`/spotify/${p.id}`);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setBusy(false);
    }
  };
  const remove = async (p: SpotifySummary) => {
    await api.playlists.spotifyRemove(p.id);
    setLists((cur) => cur.filter((x) => x.id !== p.id));
    toast(`Removed “${p.name}”`);
  };

  return (
    <section className="shelf">
      <div className="shelf-head">
        <h2>From Spotify</h2>
      </div>
      <form
        className="row gap wrap"
        onSubmit={(e) => {
          e.preventDefault();
          importIt();
        }}
      >
        <input
          className="input grow"
          placeholder="Paste a Spotify playlist link"
          value={url}
          onChange={(e) => setUrl(e.target.value)}
          aria-label="Spotify playlist link"
        />
        <button className="btn" type="submit" disabled={busy || !url.trim()}>
          {busy ? "Importing…" : "Import"}
        </button>
      </form>
      <p className="small muted">
        The list stays in sync with Spotify. Songs are found on YouTube (or in Plex) only when they play. Spotify shows
        the first 100 songs; for longer playlists, “Sync now” on the playlist gets the rest through Chosic.
      </p>
      {lists.length > 0 && (
        <div className="grid">
          {lists.map((p) => (
            <div key={p.id} className="linked-card">
              <Link to={`/spotify/${p.id}`} className="card-btn">
                <Cover src={p.thumbnail} size={148} />
                <div className="card-title">{p.name}</div>
                <div className="card-sub">
                  {p.count} songs{p.owner ? ` · ${p.owner}` : ""}
                </div>
              </Link>
              <button className="icon-btn linked-remove" aria-label={`Remove ${p.name}`} title="Remove" onClick={() => remove(p)}>
                <CloseIcon size={16} />
              </button>
            </div>
          ))}
        </div>
      )}
    </section>
  );
}

export function SpotifyPlaylistPage() {
  const { id = "" } = useParams();
  const nav = useNavigate();
  const pick = useStore((s) => s.pickPlaylist);
  const [pl, setPl] = useState<SpotifyPlaylist | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [syncing, setSyncing] = useState(false);
  const [exportOpen, setExportOpen] = useState(false);
  const [exportStartedAt, setExportStartedAt] = useState(0);
  const [copied, setCopied] = useState(false);
  const [uploading, setUploading] = useState(false);
  const toast = useStore((s) => s.toastMsg);
  const needsExport = !!pl && (pl.tracks.length >= 100 || pl.source === "export");
  const link = `https://open.spotify.com/playlist/${id}`;

  const syncNow = () => {
    if (needsExport) {
      setCopied(copyText(link));
      window.open(CHOSIC_EXPORTER, "_blank", "noopener");
      setExportOpen(true);
      setExportStartedAt(Math.floor(Date.now() / 1000));
    }
    load(true);
  };

  useEffect(() => {
    if (!exportOpen || !exportStartedAt) return;
    const timer = setInterval(() => {
      api.playlists
        .spotifyGet(id)
        .then((p) => {
          if ((p.exportAt ?? 0) < exportStartedAt) return;
          setPl(p);
          setExportOpen(false);
          toast(`Loaded all ${p.tracks.length} songs from the export`);
        })
        .catch(() => {});
    }, 3000);
    const stop = setTimeout(() => clearInterval(timer), 600_000);
    return () => {
      clearInterval(timer);
      clearTimeout(stop);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [exportOpen, exportStartedAt, id]);
  const loadExport = async (file: File | undefined | null) => {
    if (!file) return;
    if (!/\.csv$/i.test(file.name) && file.type !== "text/csv") {
      toast("That isn't a CSV file (export the playlist as CSV)");
      return;
    }
    setUploading(true);
    try {
      const p = await api.playlists.spotifyExport(id, await file.text());
      setPl(p);
      setExportOpen(false);
      toast(`Loaded all ${p.tracks.length} songs from the export`);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setUploading(false);
    }
  };

  const load = (refresh = false) => {
    if (refresh) setSyncing(true);
    api.playlists
      .spotifyGet(id, refresh)
      .then((p) => {
        setPl(p);
        setError(null);
      })
      .catch((e) => setError((e as Error).message))
      .finally(() => setSyncing(false));
  };
  useEffect(() => {
    setPl(null);
    load();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [id]);

  const queueItems = useStore((s) => s.queue?.items);
  const tracks = useMemo(() => {
    if (!pl) return [];
    const art = new Map<string, string>();
    for (const it of queueItems ?? []) {
      const th = it.track.thumbnail;
      if (th && th !== pl.thumbnail && it.track.videoId.startsWith("spotify_")) art.set(it.track.videoId, th);
    }
    if (!art.size) return pl.tracks;
    return pl.tracks.map((x) => {
      const th = art.get(x.videoId);
      return th && th !== x.thumbnail ? { ...x, thumbnail: th } : x;
    });
  }, [pl, queueItems]);

  if (error && !pl)
    return (
      <div className="page">
        <button className="btn ghost small" onClick={() => nav("/playlists")}>
          <BackIcon size={16} /> Playlists
        </button>
        <p className="error">{error}</p>
      </div>
    );
  if (!pl) return <div className="page"><div className="spinner" /></div>;
  const t = tracks;

  return (
    <div
      className="page"
      onDragOver={(e) => {
        if (e.dataTransfer.types.includes("Files")) e.preventDefault();
      }}
      onDrop={(e) => {
        if (!e.dataTransfer.files.length) return;
        e.preventDefault();
        loadExport(e.dataTransfer.files[0]);
      }}
    >
      <button className="btn ghost small" onClick={() => nav("/playlists")}>
        <BackIcon size={16} /> Playlists
      </button>
      <div className="collection-head">
        <Cover src={pl.thumbnail} size={120} />
        <div>
          <h1>{pl.name}</h1>
          <p className="muted">
            Spotify{pl.owner ? ` · ${pl.owner}` : ""} · {t.length} songs · synced {ago(pl.syncedAt)}
          </p>
        </div>
      </div>
      {pl.note && <p className="notice small">{pl.note}</p>}
      <div className="row gap wrap">
        <button className="btn" onClick={() => playTracks(t)} disabled={!t.length}>
          <PlayIcon size={16} /> Play
        </button>
        <button className="btn ghost" onClick={() => playTracks([...t].sort(() => Math.random() - 0.5))} disabled={!t.length}>
          <ShuffleIcon size={16} /> Shuffle
        </button>
        <button className="btn ghost" onClick={() => enqueue(t, "end")} disabled={!t.length}>
          <QueueIcon size={16} /> Queue all
        </button>
        <button className="btn ghost" onClick={() => pick(t)} disabled={!t.length} title="Copy these songs into one of your playlists">
          <ListIcon size={16} /> Save a copy
        </button>
        <button
          className="btn ghost"
          disabled={syncing || uploading}
          onClick={syncNow}
          title={
            needsExport
              ? "Get the first 100 songs from Spotify again, and open Chosic (with the link copied) for the full list"
              : "Get the list from Spotify again now"
          }
        >
          {syncing ? "Syncing…" : uploading ? "Loading list…" : "Sync now"}
        </button>
        <a className="btn ghost" href={`https://open.spotify.com/playlist/${pl.id}`} target="_blank" rel="noreferrer">
          <LinkIcon size={16} /> Open in Spotify
        </a>
      </div>
      {exportOpen && (
        <div className="notice export-drop">
          <strong>Full list through Chosic</strong>
          <p className="small" style={{ margin: "6px 0 8px" }}>
            {copied ? "The playlist's link is copied. " : ""}In the{" "}
            <a href={CHOSIC_EXPORTER} target="_blank" rel="noreferrer">
              Chosic
            </a>{" "}
            tab, paste {copied ? "it (Ctrl+V / ⌘V)" : "the link below"} into the playlist box, load the playlist and
            download it as CSV. The download is picked up from your Downloads folder and the full list appears here by
            itself.
          </p>
          <div className="row gap wrap" style={{ marginBottom: 8 }}>
            <code className="small">{link}</code>
            <button className="btn ghost small" onClick={() => setCopied(copyText(link))}>
              {copied ? "Copy again" : "Copy link"}
            </button>
          </div>
          <div className="row gap wrap">
            <span className="muted small">Waiting for the export… </span>
            <label className={`btn ghost small ${uploading ? "disabled" : ""}`} title="If the download went somewhere else, or you're on another device">
              {uploading ? "Loading…" : "Or choose the CSV"}
              <input
                type="file"
                accept=".csv,text/csv"
                hidden
                disabled={uploading}
                onChange={(e) => {
                  loadExport(e.target.files?.[0]);
                  e.target.value = "";
                }}
              />
            </label>
            <button className="btn ghost small" onClick={() => setExportOpen(false)}>
              Not now
            </button>
          </div>
        </div>
      )}
      {error && <p className="error small">{error}</p>}
      <TrackList tracks={t} onPlay={(i) => playTracks(t, i)} />
      {!t.length && <p className="muted">This playlist is empty on Spotify.</p>}
    </div>
  );
}

type PlaylistSort = "custom" | "title" | "artist" | "duration";

function EditPlaylistModal({
  pl,
  folders,
  onSaved,
  onClose,
}: {
  pl: Playlist;
  folders: PlaylistFolder[];
  onSaved: (updated: Playlist) => void;
  onClose: () => void;
}) {
  const toast = useStore((s) => s.toastMsg);
  const [name, setName] = useState(pl.name);
  const [description, setDescription] = useState(pl.description ?? "");
  const [folderId, setFolderId] = useState<string>(pl.folderId != null ? String(pl.folderId) : "");
  const [coverData, setCoverData] = useState<string | undefined>(undefined);
  const [clearCover, setClearCover] = useState(false);
  const [saving, setSaving] = useState(false);

  const previewCover = clearCover ? pl.tracks[0]?.thumbnail : coverData ?? pl.customCover ?? pl.tracks[0]?.thumbnail;

  const handleFile = async (f: File | undefined) => {
    if (!f) return;
    try {
      const resized = await resizeCoverImage(f, 1000);
      setCoverData(resized);
      setClearCover(false);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const submit = async () => {
    const cleanName = name.trim();
    if (!cleanName) return;
    setSaving(true);
    try {
      let next = pl;
      if (cleanName !== pl.name) {
        next = await api.playlists.update(pl.id, { name: cleanName });
      }
      const meta = await api.setPlaylistMeta(pl.id, {
        folderId: folderId ? Number(folderId) : null,
        description: description.trim() || null,
        ...(coverData ? { coverData } : {}),
        ...(clearCover ? { clearCover: true } : {}),
      });
      onSaved({
        ...next,
        name: cleanName,
        folderId: meta.folderId ?? null,
        description: meta.description ?? null,
        customCover: meta.customCover ?? null,
      });
      toast("Playlist updated");
      onClose();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setSaving(false);
    }
  };

  return (
    <Sheet onClose={onClose}>
      <h3 className="sheet-title">Edit playlist</h3>
      <div className="edit-playlist-form">
        <div className="row gap wrap center" style={{ marginBottom: 12 }}>
          <Cover src={previewCover} size={84} />
          <div className="row gap wrap">
            <label className="btn ghost small">
              Upload cover…
              <input
                type="file"
                accept="image/*"
                hidden
                onChange={(e) => {
                  handleFile(e.target.files?.[0]);
                  e.target.value = "";
                }}
              />
            </label>
            {(pl.customCover || coverData) && !clearCover && (
              <button
                type="button"
                className="btn ghost small danger"
                onClick={() => {
                  setCoverData(undefined);
                  setClearCover(true);
                }}
              >
                Reset cover
              </button>
            )}
          </div>
        </div>

        <label className="field">
          <span>Name</span>
          <input className="input" value={name} onChange={(e) => setName(e.target.value)} />
        </label>

        <label className="field">
          <span>Description</span>
          <textarea
            className="input"
            rows={3}
            placeholder="Optional notes or mood…"
            value={description}
            onChange={(e) => setDescription(e.target.value)}
          />
        </label>

        <label className="field">
          <span>Folder</span>
          <select className="input" value={folderId} onChange={(e) => setFolderId(e.target.value)}>
            <option value="">Unfiled</option>
            {folders.map((f) => (
              <option key={f.id} value={String(f.id)}>
                {f.name}
              </option>
            ))}
          </select>
        </label>

        <div className="row gap" style={{ marginTop: 14, justifyContent: "flex-end" }}>
          <button type="button" className="btn ghost" onClick={onClose}>
            Cancel
          </button>
          <button type="button" className="btn" disabled={saving || !name.trim()} onClick={submit}>
            {saving ? "Saving…" : "Save changes"}
          </button>
        </div>
      </div>
    </Sheet>
  );
}

export function PlaylistDetail() {
  const { id } = useParams();
  const nav = useNavigate();
  const toast = useStore((s) => s.toastMsg);
  const pickPlaylist = useStore((s) => s.pickPlaylist);
  const [pl, setPl] = useState<Playlist | null>(null);
  const [folders, setFolders] = useState<PlaylistFolder[]>([]);
  const [pinned, setPinned] = useState(false);
  const [editOpen, setEditOpen] = useState(false);
  const [downloading, setDownloading] = useState(false);

  // Sorting
  const [sortBy, setSortBy] = useState<PlaylistSort>("custom");
  const [sortAsc, setSortAsc] = useState(true);

  // Multi-select bulk mode
  const [selectMode, setSelectMode] = useState(false);
  const [selectedIndices, setSelectedIndices] = useState<Set<number>>(new Set());

  // Drag-and-drop state
  const [dragIdx, setDragIdx] = useState<number | null>(null);
  const [overIdx, setOverIdx] = useState<number | null>(null);

  useEffect(() => {
    const numId = Number(id);
    api.playlists.get(numId).then(setPl).catch((e) => toast(e.message));
    api.playlistFolders().then((r) => setFolders(r.folders ?? [])).catch(() => {});
    api
      .pins()
      .then((r) => setPinned((r.pins ?? []).some((p) => p.kind === "playlist" && p.itemId === String(numId))))
      .catch(() => {});
  }, [id, toast]);

  const duplicateCount = useMemo(() => {
    if (!pl) return 0;
    const seen = new Set<string>();
    let dups = 0;
    for (const t of pl.tracks) {
      if (seen.has(t.videoId)) dups++;
      else seen.add(t.videoId);
    }
    return dups;
  }, [pl]);

  // Indexed rows for sorting while preserving original indices
  const displayed = useMemo(() => {
    if (!pl) return [] as { track: Track; origIdx: number }[];
    const rows = pl.tracks.map((track, origIdx) => ({ track, origIdx }));
    if (sortBy === "custom") return rows;
    const dir = sortAsc ? 1 : -1;
    return [...rows].sort((a, b) => {
      switch (sortBy) {
        case "title":
          return a.track.title.localeCompare(b.track.title, undefined, { sensitivity: "base" }) * dir;
        case "artist":
          return a.track.artist.localeCompare(b.track.artist, undefined, { sensitivity: "base" }) * dir;
        case "duration":
          return ((a.track.duration ?? 0) - (b.track.duration ?? 0)) * dir;
        default:
          return 0;
      }
    });
  }, [pl, sortBy, sortAsc]);

  if (!pl) return <div className="page"><div className="spinner" /></div>;

  const coverSrc = pl.customCover || pl.tracks[0]?.thumbnail;
  const canDrag = sortBy === "custom" && !selectMode;

  const save = async (tracks = pl.tracks, name?: string) => {
    const updated = await api.playlists.update(pl.id, { tracks, name });
    setPl((cur) => ({
      ...updated,
      folderId: updated.folderId ?? cur?.folderId,
      description: updated.description ?? cur?.description,
      customCover: updated.customCover ?? cur?.customCover,
    }));
  };

  const move = (i: number, d: number) => {
    const j = i + d;
    if (j < 0 || j >= pl.tracks.length) return;
    const t = [...pl.tracks];
    [t[i], t[j]] = [t[j], t[i]];
    save(t);
  };

  const dropReorder = (from: number, to: number) => {
    if (from === to || from < 0 || to < 0 || from >= pl.tracks.length || to >= pl.tracks.length) return;
    const next = [...pl.tracks];
    const [moved] = next.splice(from, 1);
    next.splice(to, 0, moved);
    save(next);
  };

  const removeDuplicates = async () => {
    const seen = new Set<string>();
    const deduped = pl.tracks.filter((t) => {
      if (seen.has(t.videoId)) return false;
      seen.add(t.videoId);
      return true;
    });
    await save(deduped);
    toast(`Removed ${pl.tracks.length - deduped.length} duplicate track${pl.tracks.length - deduped.length === 1 ? "" : "s"}`);
  };

  const togglePin = async () => {
    try {
      if (pinned) {
        await api.removePin("playlist", String(pl.id));
        setPinned(false);
        toast(`Unpinned “${pl.name}”`);
      } else {
        await api.addPin({
          kind: "playlist",
          itemId: String(pl.id),
          title: pl.name,
          subtitle: `${pl.tracks.length} tracks`,
          thumbnail: coverSrc ?? null,
        });
        setPinned(true);
        toast(`Pinned “${pl.name}”`);
      }
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const handleShare = async () => {
    const res = await shareItem({
      title: pl.name,
      text: `${pl.name} (${pl.tracks.length} tracks)`,
      url: playlistShareUrl(pl.id, pl.name),
    });
    if (res === "copied") toast("Playlist link copied");
  };

  const handleDownloadAll = async () => {
    if (!isOfflineStorageSupported()) {
      toast("Offline downloads require HTTPS or localhost");
      return;
    }
    setDownloading(true);
    toast(`Downloading ${pl.tracks.length} tracks…`);
    try {
      await downloadCollection(pl.tracks, (t) => streamUrl(t.videoId));
      toast(`Finished downloading “${pl.name}”`);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setDownloading(false);
    }
  };

  const toggleSelect = (origIdx: number) => {
    setSelectedIndices((prev) => {
      const next = new Set(prev);
      if (next.has(origIdx)) next.delete(origIdx);
      else next.add(origIdx);
      return next;
    });
  };

  const selectedTracks = pl.tracks.filter((_, idx) => selectedIndices.has(idx));

  const removeSelected = async () => {
    if (!selectedIndices.size) return;
    if (!confirm(`Remove ${selectedIndices.size} selected track${selectedIndices.size === 1 ? "" : "s"} from “${pl.name}”?`)) return;
    const next = pl.tracks.filter((_, idx) => !selectedIndices.has(idx));
    await save(next);
    setSelectedIndices(new Set());
    setSelectMode(false);
    toast("Removed selected tracks");
  };

  return (
    <div className="page">
      <button className="btn ghost small" onClick={() => nav("/playlists")}>
        <BackIcon size={16} /> Playlists
      </button>
      <div className="collection-head">
        <Cover src={coverSrc} size={120} />
        <div>
          <h1
            contentEditable
            suppressContentEditableWarning
            onBlur={(e) => {
              const n = e.currentTarget.textContent?.trim();
              if (n && n !== pl.name) save(undefined, n);
            }}
          >
            {pl.name}
          </h1>
          {pl.description && <p className="playlist-desc">{pl.description}</p>}
          <p className="muted small">{pl.tracks.length} tracks · tap the name to rename</p>
        </div>
      </div>

      <div className="row gap wrap">
        <button className="btn" onClick={() => playTracks(displayed.map((d) => d.track))} disabled={!pl.tracks.length}>
          <PlayIcon size={16} /> Play
        </button>
        <button
          className="btn ghost"
          onClick={() => playTracks([...pl.tracks].sort(() => Math.random() - 0.5))}
          disabled={!pl.tracks.length}
        >
          <ShuffleIcon size={16} /> Shuffle
        </button>
        <button className="btn ghost" onClick={() => enqueue(pl.tracks, "end")} disabled={!pl.tracks.length}>
          <QueueIcon size={16} /> Queue all
        </button>
        <button className="btn ghost" onClick={() => setEditOpen(true)}>
          Edit
        </button>
        <button className={`btn ghost ${pinned ? "on" : ""}`} onClick={togglePin}>
          {pinned ? "Pinned" : "Pin"}
        </button>
        <button className="btn ghost" onClick={handleShare}>
          Share
        </button>
        <button className="btn ghost" disabled={!pl.tracks.length || downloading} onClick={handleDownloadAll}>
          {downloading ? "Downloading…" : "Download All"}
        </button>
        <button
          className={`btn ghost ${selectMode ? "on" : ""}`}
          disabled={!pl.tracks.length}
          onClick={() => {
            setSelectMode((s) => {
              if (s) setSelectedIndices(new Set());
              return !s;
            });
          }}
        >
          {selectMode ? "Done" : "Select"}
        </button>
        <button
          className="btn ghost danger"
          onClick={async () => {
            if (!confirm(`Delete “${pl.name}”?`)) return;
            await api.playlists.remove(pl.id);
            nav("/playlists");
          }}
        >
          <TrashIcon size={16} /> Delete
        </button>
      </div>

      {/* Sort & Multi-select Controls */}
      {pl.tracks.length > 0 && (
        <div className="row gap wrap" style={{ marginTop: 12 }}>
          <div className="sort-picker">
            <select
              className="input"
              value={sortBy}
              onChange={(e) => setSortBy(e.target.value as PlaylistSort)}
              aria-label="Sort playlist tracks"
            >
              <option value="custom">Custom order</option>
              <option value="title">Title</option>
              <option value="artist">Artist</option>
              <option value="duration">Duration</option>
            </select>
            {sortBy !== "custom" && (
              <button className="btn ghost small" onClick={() => setSortAsc((a) => !a)}>
                {sortAsc ? "↑ Asc" : "↓ Desc"}
              </button>
            )}
          </div>
          {selectMode && (
            <button
              className="btn ghost small"
              onClick={() => {
                if (selectedIndices.size === pl.tracks.length) setSelectedIndices(new Set());
                else setSelectedIndices(new Set(pl.tracks.map((_, idx) => idx)));
              }}
            >
              {selectedIndices.size === pl.tracks.length ? "Deselect All" : "Select All"}
            </button>
          )}
        </div>
      )}

      {/* Sorted banner */}
      {sortBy !== "custom" && (
        <div className="notice row between wrap">
          <span className="small">
            Sorted by <strong>{sortBy}</strong> ({sortAsc ? "ascending" : "descending"}). Reordering is paused while sorted.
          </span>
          <div className="row gap">
            <button
              className="btn ghost small"
              onClick={() => {
                save(displayed.map((d) => d.track));
                setSortBy("custom");
                toast("Saved sorted order");
              }}
            >
              Save order
            </button>
            <button className="btn small" onClick={() => setSortBy("custom")}>
              Reset order
            </button>
          </div>
        </div>
      )}

      {/* Duplicate Detection Banner */}
      {duplicateCount > 0 && (
        <div className="notice dup-banner row between wrap">
          <span className="small">
            {duplicateCount} duplicate track{duplicateCount === 1 ? "" : "s"} found in this playlist.
          </span>
          <button className="btn small" onClick={removeDuplicates}>
            Remove duplicates
          </button>
        </div>
      )}

      <div className="track-list">
        {displayed.map(({ track: t, origIdx }, viewIdx) => {
          const isDragging = dragIdx === origIdx;
          const isOver = overIdx === origIdx && dragIdx !== null && dragIdx !== origIdx;
          const overClass = isOver ? (dragIdx! < origIdx ? "over-below" : "over-above") : "";
          return (
            <div
              key={`${t.videoId}-${origIdx}`}
              className={`queue-item ${isDragging ? "dragging" : ""} ${overClass}`}
              draggable={canDrag}
              onDragStart={(e) => {
                if (!canDrag) return;
                setDragIdx(origIdx);
                e.dataTransfer.effectAllowed = "move";
                e.dataTransfer.setData("text/plain", String(origIdx));
              }}
              onDragOver={(e) => {
                if (!canDrag || dragIdx === null) return;
                e.preventDefault();
                e.dataTransfer.dropEffect = "move";
                if (overIdx !== origIdx) setOverIdx(origIdx);
              }}
              onDrop={(e) => {
                if (!canDrag || dragIdx === null) return;
                e.preventDefault();
                dropReorder(dragIdx, origIdx);
                setDragIdx(null);
                setOverIdx(null);
              }}
              onDragEnd={() => {
                setDragIdx(null);
                setOverIdx(null);
              }}
            >
              <TrackRow
                track={t}
                onPlay={() =>
                  selectMode ? toggleSelect(origIdx) : playTracks(displayed.map((d) => d.track), viewIdx)
                }
                leading={
                  selectMode ? (
                    <input
                      type="checkbox"
                      className="bulk-check"
                      checked={selectedIndices.has(origIdx)}
                      onChange={() => toggleSelect(origIdx)}
                      aria-label={`Select ${t.title}`}
                    />
                  ) : sortBy === "custom" ? (
                    <span className="row">
                      <span className="drag-handle" title="Drag to reorder" aria-hidden>
                        <DragIcon size={16} />
                      </span>
                      <span className="reorder">
                        <button className="icon-btn tiny" onClick={() => move(origIdx, -1)} aria-label="Move up">
                          ▲
                        </button>
                        <button className="icon-btn tiny" onClick={() => move(origIdx, 1)} aria-label="Move down">
                          ▼
                        </button>
                      </span>
                    </span>
                  ) : undefined
                }
                trailing={
                  !selectMode ? (
                    <button
                      className="icon-btn"
                      aria-label="Remove"
                      onClick={() => save(pl.tracks.filter((_, j) => j !== origIdx))}
                    >
                      <CloseIcon size={18} />
                    </button>
                  ) : undefined
                }
              />
            </div>
          );
        })}
      </div>

      {/* Bulk Action Bar */}
      {selectMode && selectedIndices.size > 0 && (
        <div className="bulk-bar" role="region" aria-label="Bulk actions">
          <strong className="bulk-count">{selectedIndices.size} selected</strong>
          <div className="row gap wrap">
            <button
              className="btn ghost small"
              onClick={() => {
                enqueue(selectedTracks, "next");
                toast(`Playing ${selectedTracks.length} next`);
              }}
            >
              <PlayNextIcon size={15} /> Play Next
            </button>
            <button
              className="btn ghost small"
              onClick={() => {
                enqueue(selectedTracks, "end");
                toast(`Added ${selectedTracks.length} to queue`);
              }}
            >
              <QueueIcon size={15} /> Add to Queue
            </button>
            <button className="btn ghost small" onClick={() => pickPlaylist(selectedTracks)}>
              <ListIcon size={15} /> Add to Playlist
            </button>
            <button className="btn ghost small danger" onClick={removeSelected}>
              <TrashIcon size={15} /> Remove selected
            </button>
          </div>
        </div>
      )}

      {editOpen && (
        <EditPlaylistModal
          pl={pl}
          folders={folders}
          onSaved={(updated) => setPl(updated)}
          onClose={() => setEditOpen(false)}
        />
      )}
    </div>
  );
}
