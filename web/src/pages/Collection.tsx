import { useEffect, useMemo, useRef, useState } from "react";
import { useNavigate, useParams, useSearchParams } from "react-router-dom";
import { api, isNotConnected, type Track } from "../lib/api";
import {
  downloadCollection,
  isOfflineStorageSupported,
  removeDownload,
  useOfflineDownloads,
} from "../lib/offlineDownloads";
import { enqueue, playTracks } from "../lib/player";
import { collectionShareUrl, shareItem } from "../lib/share";
import { useStore } from "../lib/store";
import { BackIcon, LinkIcon, ListIcon, PlayIcon, QueueIcon, ShuffleIcon } from "../components/Icons";
import { Cover, TrackList } from "../components/TrackRow";
import { artistLink } from "../components/Shelf";

function shuffled<T>(a: T[]) {
  const b = [...a];
  for (let i = b.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [b[i], b[j]] = [b[j], b[i]];
  }
  return b;
}

/** A YouTube Music playlist, mix or album. */
export default function Collection() {
  const { id = "" } = useParams();
  const [params] = useSearchParams();
  const nav = useNavigate();
  const pick = useStore((s) => s.pickPlaylist);
  const toast = useStore((s) => s.toastMsg);
  const [tracks, setTracks] = useState<Track[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  // Whether this playlist is linked on the Playlists page. Until the check answers (or if it
  // fails) the button offers to link; linking twice just updates the link.
  const [linked, setLinked] = useState(false);
  const isAlbum = id.startsWith("MPRE");
  // A podcast loads a page of episodes per YouTube call: the newest on open, more as you scroll
  // to the end. Its name comes from the episodes (or the card it was opened from), not from a
  // separate lookup, so opening one is a single call.
  const isPodcast = id.startsWith("MPSP");
  // Opened from a card the title comes along; albums always fetch info too for artist & cover metadata.
  const given = params.get("title");
  const [info, setInfo] = useState<{ title?: string | null; artist?: string | null; thumbnail?: string | null } | null>(null);
  const title =
    given ?? info?.title ?? (isPodcast ? tracks?.[0]?.artist : null) ?? (isAlbum ? "Album" : isPodcast ? "Podcast" : "Playlist");
  const albumArtist = isAlbum ? info?.artist ?? tracks?.[0]?.artist ?? null : null;

  useEffect(() => {
    setInfo(null);
    if ((!given || isAlbum) && !isPodcast) api.playlistInfo(id).then(setInfo).catch(() => {});
  }, [id, given, isAlbum, isPodcast]);

  const offline = useOfflineDownloads();
  const downloadStats = useMemo(() => {
    const list = tracks ?? [];
    const uniqueIds = [...new Set(list.map((t) => t.videoId).filter(Boolean))];
    const downloadedSet = new Set(offline.items.map((it) => it.track.videoId));
    let downloaded = 0;
    let active = 0;
    for (const vid of uniqueIds) {
      if (downloadedSet.has(vid)) downloaded++;
      const task = offline.tasks[vid];
      if (task && (task.status === "queued" || task.status === "downloading")) active++;
    }
    return { total: uniqueIds.length, downloaded, active, uniqueIds };
  }, [tracks, offline.items, offline.tasks]);

  const [next, setNext] = useState<string | null>(null);
  const [loadingMore, setLoadingMore] = useState(false);
  const [moreError, setMoreError] = useState(false);
  const sentinel = useRef<HTMLDivElement>(null);
  // The page being shown, so episodes still loading for a page you've left are dropped.
  const shown = useRef(id);
  shown.current = id;

  useEffect(() => {
    setTracks(null);
    setError(null);
    setNext(null);
    setMoreError(false);
    const fail = (e: Error) => (isNotConnected(e) ? setTracks([]) : setError(e.message));
    if (isPodcast) {
      api
        .podcast(id)
        .then((p) => {
          if (shown.current !== id) return;
          setTracks(p.tracks);
          setNext(p.continuation ?? null);
        })
        .catch(fail);
    } else {
      api.playlist(id).then(setTracks).catch(fail);
    }
    setLinked(false);
    api.playlists
      .linked()
      .then((all) => setLinked(all.some((p) => p.id === id)))
      .catch(() => {});
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [id]);

  const loadMore = (token: string) => {
    const at = id;
    setLoadingMore(true);
    setMoreError(false);
    api
      .podcastMore(id, token)
      .then((p) => {
        if (shown.current !== at) return;
        setTracks((t) => {
          const have = new Set((t ?? []).map((x) => x.videoId));
          return [...(t ?? []), ...p.tracks.filter((x) => !have.has(x.videoId))];
        });
        // A page with nothing on it ends the list rather than asking forever.
        setNext(p.tracks.length > 0 ? p.continuation ?? null : null);
      })
      .catch(() => shown.current === at && setMoreError(true))
      .finally(() => setLoadingMore(false));
  };

  // Load the next page when the end of the list comes near (inside the scrolling pane). Rebuilt
  // after each page, so a page too short to fill the screen loads the next one.
  useEffect(() => {
    const el = sentinel.current;
    if (!el || !next || loadingMore || moreError) return;
    const io = new IntersectionObserver(
      (entries) => {
        if (entries.some((e) => e.isIntersecting)) {
          io.disconnect();
          loadMore(next);
        }
      },
      { root: el.closest(".content"), rootMargin: "0px 0px 600px 0px" },
    );
    io.observe(el);
    return () => io.disconnect();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [next, loadingMore, moreError]);

  const toggleLink = async () => {
    try {
      if (linked) {
        await api.playlists.unlink(id);
        setLinked(false);
        toast("Removed from Playlists");
      } else {
        await api.playlists.link({
          id,
          title,
          subtitle: info?.artist ?? (isAlbum ? tracks?.[0]?.artist ?? null : null),
          thumbnail: info?.thumbnail ?? tracks?.[0]?.thumbnail ?? null,
        });
        setLinked(true);
        toast(`“${title}” is now in Playlists`);
      }
    } catch (e) {
      toast(`Couldn't ${linked ? "remove the link" : "link it"}: ${(e as Error).message}`);
    }
  };

  const handleDownloadAll = async () => {
    if (!tracks || !tracks.length) return;
    if (!isOfflineStorageSupported()) {
      toast("Offline downloads require HTTPS or localhost");
      return;
    }
    toast(`Downloading ${tracks.length} tracks…`);
    await downloadCollection(tracks, (t) => "/api/stream/" + encodeURIComponent(t.videoId));
  };

  const handleRemoveDownloads = async () => {
    if (!downloadStats.uniqueIds.length) return;
    await Promise.all(downloadStats.uniqueIds.map((vid) => removeDownload(vid)));
    toast("Removed offline downloads");
  };

  const handleShare = async () => {
    const res = await shareItem({
      title,
      url: collectionShareUrl(id, title),
    });
    if (res === "copied") toast("Link copied");
    else if (res === "shared") toast("Shared");
  };

  const allDownloaded = downloadStats.total > 0 && downloadStats.downloaded === downloadStats.total;

  return (
    <div className="page">
      <button className="btn ghost small" onClick={() => nav(-1)}>
        <BackIcon size={16} /> Back
      </button>
      <div className="collection-head">
        <Cover src={info?.thumbnail ?? tracks?.[0]?.thumbnail} size={120} />
        <div>
          <h1>{title}</h1>
          {albumArtist && (
            <button className="link-btn" onClick={() => nav(artistLink(albumArtist))}>
              {albumArtist}
            </button>
          )}
          <p className="muted">
            {!tracks
              ? "Loading…"
              : isPodcast
                ? `${tracks.length} episode${tracks.length === 1 ? "" : "s"}${next ? " so far, newest first" : ""}`
                : `${tracks.length} tracks`}
          </p>
        </div>
      </div>
      {tracks && tracks.length > 0 && (
        <div className="row gap wrap">
          <button className="btn" onClick={() => playTracks(tracks)}>
            <PlayIcon size={16} /> Play
          </button>
          <button className="btn ghost" onClick={() => playTracks(shuffled(tracks))}>
            <ShuffleIcon size={16} /> Shuffle
          </button>
          <button className="btn ghost" onClick={() => enqueue(tracks, "end")}>
            <QueueIcon size={16} /> Queue all
          </button>
          <button className="btn ghost" onClick={() => pick(tracks)} title="Copy these tracks into one of your playlists">
            <ListIcon size={16} /> Save a copy
          </button>
          <button
            className={`btn ghost ${linked ? "on" : ""}`}
            onClick={toggleLink}
            aria-pressed={linked}
            title={
              linked
                ? "Remove the link from your Playlists page"
                : "Show this on your Playlists page. It opens from YouTube Music each time, so it stays up to date."
            }
          >
            <LinkIcon size={16} /> {linked ? "Linked in Playlists" : "Link in Playlists"}
          </button>
          {allDownloaded ? (
            <button
              className="btn ghost on"
              onClick={handleRemoveDownloads}
              title="Remove offline copies of these tracks"
            >
              Downloaded ({downloadStats.downloaded}/{downloadStats.total}) · Remove
            </button>
          ) : (
            <button
              className="btn ghost"
              disabled={downloadStats.active > 0}
              onClick={handleDownloadAll}
              title="Save all tracks for offline playback on this device"
            >
              <svg
                width={16}
                height={16}
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                strokeWidth={2}
                strokeLinecap="round"
                strokeLinejoin="round"
                aria-hidden
              >
                <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4M7 10l5 5 5-5M12 15V3" />
              </svg>
              {downloadStats.active > 0
                ? `Downloading (${downloadStats.downloaded}/${downloadStats.total})…`
                : downloadStats.downloaded > 0
                  ? `Download all (${downloadStats.downloaded}/${downloadStats.total})`
                  : "Download all"}
            </button>
          )}
          {downloadStats.downloaded > 0 && !allDownloaded && (
            <button className="btn ghost small danger" onClick={handleRemoveDownloads}>
              Remove downloads
            </button>
          )}
          <button className="btn ghost" onClick={handleShare} title="Share link">
            <svg
              width={16}
              height={16}
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth={2}
              strokeLinecap="round"
              strokeLinejoin="round"
              aria-hidden
            >
              <path d="M4 12v8a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-8M16 6l-4-4-4 4M12 2v13" />
            </svg>
            Share
          </button>
        </div>
      )}
      {error && <p className="error">{error}</p>}
      {!tracks && !error && <div className="spinner" />}
      {tracks && <TrackList tracks={tracks} onPlay={(i) => playTracks(tracks, i)} />}
      <div ref={sentinel} aria-hidden />
      {loadingMore && <div className="spinner" />}
      {moreError && (
        <p className="muted">
          Couldn&apos;t load more episodes.{" "}
          <button className="link-btn" onClick={() => next && loadMore(next)}>
            Try again
          </button>
        </p>
      )}
    </div>
  );
}
