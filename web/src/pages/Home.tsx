import { useEffect, useMemo, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { api, isNotConnected, type Shelf, type Status } from "../lib/api";
import { ShelfView } from "../components/Shelf";
import ProfileToggle from "../components/ProfileToggle";
import { useConnect } from "../lib/connect";
import { useProfile } from "../lib/profile";
import { fetchStatus, loadStatus, useStatus, useYoutubeOn, youtubeOn, sourceOn } from "../lib/serverStatus";
import { randomFolderTracks, useMusicFolder } from "../lib/localFolder";
import { useStore } from "../lib/store";

export default function Home() {
  const [shelves, setShelves] = useState<Shelf[] | null>(null);
  const [personal, setPersonal] = useState<Shelf[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [offline, setOffline] = useState(false);
  const [unseenReleases, setUnseenReleases] = useState(0);
  // Infinite scroll, like YouTube Music's own home page: the token for the next shelves, fetched
  // only when you scroll near the bottom (one YouTube call per page, cached on the server).
  const [next, setNext] = useState<string | null>(null);
  const [loadingMore, setLoadingMore] = useState(false);
  const [moreError, setMoreError] = useState<string | null>(null);
  // Bumped by a refresh so a page still loading for the old feed is dropped.
  const generation = useRef(0);
  const seenTokens = useRef<Set<string>>(new Set());
  const sentinel = useRef<HTMLDivElement>(null);

  const openConnect = useStore((s) => s.openConnect);
  const devices = useConnect((s) => s.devices);
  const selfDeviceId = useConnect((s) => s.deviceId);
  const otherDevices = devices.filter((d) => d.deviceId !== selfDeviceId).length;

  // Folder shelf state (used here so we can deduplicate the server's "From your music folder" shelf)
  const folderReady = useMusicFolder((s) => s.state === "ready");
  const folderTracks = useMusicFolder((s) => s.tracks);
  const folderOn = sourceOn(useStatus(), "local");
  const folderShelf = useMemo<Shelf | null>(() => {
    if (!folderReady || !folderOn || !folderTracks) return null;
    const items = randomFolderTracks(20).map((t) => ({
      kind: "song" as const,
      title: t.title,
      subtitle: t.artist,
      videoId: t.videoId,
      track: t,
    }));
    return items.length ? { title: "From your music folder", items } : null;
  }, [folderReady, folderOn, folderTracks]);

  // The YouTube sign-in expired (YouTube answers as if signed out) and refreshing it failed:
  // why, for the warning next to Refresh. Checked after the feed loads, since that request is
  // what tells the server whether the sign-in still works.
  const [tokenWarn, setTokenWarn] = useState<string | null>(null);
  const checkToken = () =>
    fetchStatus()
      .then((s) => setTokenWarn(youtubeOn(s) ? tokenProblem(s.ytmusic) : null))
      .catch(() => {});
  const youtube = useYoutubeOn();

  const [refreshing, setRefreshing] = useState(false);
  const load = (refresh = false) => {
    const gen = ++generation.current;
    seenTokens.current.clear();
    if (refresh) setRefreshing(true);
    setMoreError(null);
    api
      .home(refresh)
      .then((r) => {
        if (gen !== generation.current) return;
        setShelves(r.shelves);
        setNext(r.continuation ?? null);
      })
      .catch((e) => (isNotConnected(e) ? setOffline(true) : setError(e.message)))
      .finally(() => {
        setRefreshing(false);
        checkToken();
      });
    // Personal mixes come from YouTube; with YouTube off the home feed itself is built from your libraries.
    loadStatus().then((s) => {
      if (gen !== generation.current) return;
      if (youtubeOn(s)) api.discover().then((r) => setPersonal(r.shelves)).catch(() => {});
      else setPersonal([]);
    });
    api
      .whatsNew()
      .then((wn) => {
        if (gen === generation.current) setUnseenReleases(wn.unseenCount);
      })
      .catch(() => {});
  };
  useEffect(() => {
    load();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const loadMore = (token: string) => {
    if (seenTokens.current.has(token)) {
      setNext(null);
      return;
    }
    seenTokens.current.add(token);
    const gen = generation.current;
    setLoadingMore(true);
    setMoreError(null);
    api
      .homeMore(token)
      .then((r) => {
        if (gen !== generation.current) return;
        setShelves((s) => [...(s ?? []), ...r.shelves]);
        // A page with nothing on it, or a duplicate continuation token, ends the feed cleanly.
        const cont = r.continuation ?? null;
        setNext(r.shelves.length > 0 && cont && !seenTokens.current.has(cont) ? cont : null);
      })
      .catch((e) => {
        if (gen !== generation.current) return;
        seenTokens.current.delete(token);
        setMoreError((e as Error)?.message || "Request failed");
      })
      .finally(() => setLoadingMore(false));
  };

  // Watch the end of the list inside the scrolling pane, starting a little before it shows. The
  // observer is rebuilt after each page, so a page too short to fill the screen loads the next.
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
      { root: el.closest(".content"), rootMargin: "0px 0px 900px 0px" },
    );
    io.observe(el);
    return () => io.disconnect();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [next, loadingMore, moreError]);

  const displayedShelves = useMemo(() => {
    if (!shelves) return null;
    if (!folderShelf) return shelves;
    return shelves.filter((s) => s.title.trim().toLowerCase() !== "from your music folder");
  }, [shelves, folderShelf]);

  const fresh = useProfile((s) => s.active === "fresh");
  const chipStyle: React.CSSProperties = {
    display: "inline-flex",
    alignItems: "center",
    gap: 7,
    padding: "7px 13px",
    borderRadius: 999,
    background: "var(--surface, var(--bg-2))",
    border: "1px solid var(--border, var(--line))",
    color: "var(--text)",
    textDecoration: "none",
    fontSize: 13,
    fontWeight: 600,
    whiteSpace: "nowrap",
    flexShrink: 0,
  };

  return (
    <div className="page">
      <style>{`
        @keyframes ytp-shimmer {
          0% { background-position: -400px 0; }
          100% { background-position: 400px 0; }
        }
        .ytp-skel {
          background: linear-gradient(90deg, var(--surface, var(--bg-2)) 25%, var(--surface-2, var(--bg-3)) 50%, var(--surface, var(--bg-2)) 75%);
          background-size: 800px 100%;
          animation: ytp-shimmer 1.4s ease-in-out infinite;
        }
      `}</style>
      <div className="row between home-head">
        <h1>Listen now</h1>
        <div className="row gap">
          <ProfileToggle compact />
          {tokenWarn && youtube && (
            <Link to="/settings" className="token-warn" title={tokenWarn} aria-label={`Token Expired. ${tokenWarn}`}>
              <svg viewBox="0 0 24 24" width="18" height="18" aria-hidden>
                <path d="M10.3 3.9 1.9 18a2 2 0 0 0 1.7 3h16.8a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z" fill="#e5383b" />
                <path d="M12 9v4.5M12 17h.01" stroke="#fff" strokeWidth="2.2" strokeLinecap="round" />
              </svg>
              Token Expired
            </Link>
          )}
          <button
            className="btn ghost small"
            disabled={refreshing}
            onClick={() => load(true)}
            title={youtube ? "Get a fresh feed from YouTube Music" : "Build the feed again from your libraries"}
          >
            {refreshing ? "Refreshing…" : "Refresh"}
          </button>
        </div>
      </div>

      {/* Horizontal scrollable Quick Discovery Bar */}
      <div
        className="shelf-scroll"
        aria-label="Quick discovery"
        style={{ display: "flex", gap: 8, margin: "4px 0 16px", paddingBottom: 4 }}
      >
        <Link to="/whats-new" style={chipStyle}>
          <span>What&apos;s New</span>
          {unseenReleases > 0 && (
            <span
              style={{
                background: "var(--accent)",
                color: "#fff",
                borderRadius: 999,
                padding: "1px 7px",
                fontSize: 11,
                fontWeight: 700,
              }}
            >
              {unseenReleases}
            </span>
          )}
        </Link>
        <Link to="/stats" style={chipStyle}>
          <span>Recap</span>
        </Link>
        <Link to="/history" style={chipStyle}>
          <span>History</span>
        </Link>
        <Link to="/social" style={chipStyle}>
          <span>Jam &amp; Collab</span>
        </Link>
        <button type="button" onClick={openConnect} style={chipStyle}>
          <span>Devices</span>
          {otherDevices > 0 && (
            <span
              style={{
                background: "var(--ok)",
                color: "#04210f",
                borderRadius: 999,
                padding: "1px 7px",
                fontSize: 11,
                fontWeight: 700,
              }}
            >
              {otherDevices}
            </span>
          )}
        </button>
      </div>

      {fresh && (
        <p className="fresh-note small">
          <strong>Fresh start</strong> — you're listening as a brand-new user: no history, not signed in to YouTube, nothing
          scrobbled or added to your YouTube history. Recommendations build up from what you play here.
        </p>
      )}
      {personal.map((s) => (
        <ShelfView key={`p-${s.title}`} shelf={s} />
      ))}
      {folderShelf && <ShelfView shelf={folderShelf} />}
      {error && <p className="error">{error}</p>}
      {offline && <p className="muted">Your mixes and recommendations will appear here once you're connected.</p>}

      {/* Shimmer skeleton placeholders while initial Home loads */}
      {!displayedShelves && !error && !offline && (
        <div aria-label="Loading home feed" aria-busy="true">
          {[0, 1, 2].map((row) => (
            <section key={row} className="shelf">
              <div className="ytp-skel" style={{ width: 170, height: 22, borderRadius: 6, marginBottom: 12 }} />
              <div className="shelf-scroll">
                {[0, 1, 2, 3, 4, 5].map((card) => (
                  <div key={card} className="card" style={{ width: 148 }}>
                    <div className="ytp-skel" style={{ width: 148, height: 148, borderRadius: 8 }} />
                    <div className="ytp-skel" style={{ width: "80%", height: 14, borderRadius: 4, marginTop: 9 }} />
                    <div className="ytp-skel" style={{ width: "55%", height: 12, borderRadius: 4, marginTop: 6 }} />
                  </div>
                ))}
              </div>
            </section>
          ))}
        </div>
      )}

      {displayedShelves?.map((s, i) => <ShelfView key={`${s.title}-${i}`} shelf={s} />)}
      <div ref={sentinel} aria-hidden />
      {loadingMore && <div className="spinner" />}
      {moreError && (
        <p className="muted">
          Couldn&apos;t load more: {moreError}.{" "}
          <button className="link-btn" onClick={() => next && loadMore(next)}>
            Try again
          </button>
        </p>
      )}
      {displayedShelves && displayedShelves.length > 0 && next === null && !loadingMore && !moreError && (
        <div
          className="row center"
          style={{
            justifyContent: "center",
            gap: 12,
            padding: "20px 0 12px",
            borderTop: "1px solid var(--border, var(--line))",
            marginTop: 8,
          }}
        >
          <span className="muted small">You&apos;re all caught up</span>
          <button
            className="btn ghost small"
            disabled={refreshing}
            onClick={() => {
              load(true);
              document.querySelector(".content")?.scrollTo({ top: 0, behavior: "smooth" });
            }}
          >
            {refreshing ? "Refreshing…" : "Refresh"}
          </button>
        </div>
      )}
      {displayedShelves && displayedShelves.length === 0 && !youtube && (
        <p className="muted">
          YouTube is off, so Home is built from your libraries and what you play. Connect Plex or Jellyfin, or add a music
          folder, in <Link to="/settings#sources">Settings</Link>.
        </p>
      )}
      {displayedShelves && displayedShelves.length < 3 && !fresh && youtube && (
        <p className="muted">
          Tip: add your YouTube Music cookie in <Link to="/settings">Settings</Link> for personalised mixes, Quick picks and
          your Supermix.
        </p>
      )}
    </div>
  );
}

const BROWSER_NAMES: Record<string, string> = {
  firefox: "Firefox",
  chrome: "Chrome",
  chromium: "Chromium",
  brave: "Brave",
  edge: "Edge",
  vivaldi: "Vivaldi",
  opera: "Opera",
};

/**
 * Why the YouTube sign-in needs attention, or null: YouTube treats it as signed out (it expired)
 * and the last refresh from the browser failed (or it was pasted by hand, which can't refresh).
 */
function tokenProblem(y: Status["ytmusic"]): string | null {
  if (!y.authenticated || !y.expiredSince) return null;
  const browser = y.source?.startsWith("browser:") ? y.source.slice(8).split(":")[0] : null;
  if (browser && !y.syncError) return null; // the next refresh from the browser may still fix it
  const since = new Date(y.expiredSince * 1000).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
  const refresh = browser
    ? `Refreshing it from ${BROWSER_NAMES[browser] ?? browser} on the server failed too: ${y.syncError}`
    : "It was pasted in by hand, so it can't refresh itself.";
  const fix = y.signinBrowserUrl
    ? "Click to open Settings, then sign in again in the server's browser."
    : "Click to sign in again in Settings.";
  return (
    `Your YouTube Music sign-in has expired: since ${since}, YouTube treats the app as a signed-out visitor, ` +
    `so Home shows general picks instead of your mixes, and your likes and history aren't used. ${refresh} ` +
    fix
  );
}
