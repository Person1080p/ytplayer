import { useEffect, useRef, useState } from "react";
import { Link, NavLink, Route, Routes, useLocation, useNavigate } from "react-router-dom";
import { api } from "./lib/api";
import { initPlayer, next, previous, seek, setVolume, toggle } from "./lib/player";
import { startConnect, stopConnect, useConnect } from "./lib/connect";
import { loadProfile, useProfile } from "./lib/profile";
import { loadLibraryIds } from "./lib/library";
import { fetchStatus } from "./lib/serverStatus";
import { useStore } from "./lib/store";
import ProfileToggle from "./components/ProfileToggle";
import { useTailnet } from "./lib/tailnet";
import { setToken as saveToken, useConnection, useTransportReady, watchConnection } from "./lib/transport";
import OAuthReturn from "./pages/OAuthReturn";
import { HomeIcon, LibraryIcon, ListIcon, QueueIcon, SearchIcon, SettingsIcon } from "./components/Icons";
import { NowPlaying, PlayerBar } from "./components/Player";
import { AudioSourceSheet, PlaylistPicker, Toast, TrackMenu } from "./components/Sheets";
import Home from "./pages/Home";
import Search from "./pages/Search";
import Collection from "./pages/Collection";
import Artist, { ArtistByName, BrowseGrid } from "./pages/Artist";
import QueuePage from "./pages/QueuePage";
import { PlaylistDetail, PlaylistsPage, SpotifyPlaylistPage } from "./pages/Playlists";
import Library from "./pages/Library";
import Settings from "./pages/Settings";
import StatsRecap from "./pages/StatsRecap";
import HistoryPage from "./pages/HistoryPage";
import WhatsNew from "./pages/WhatsNew";
import SocialHub from "./pages/SocialHub";
import ScrobblePlaylistPage from "./pages/ScrobblePlaylistPage";

type MiniIconProps = { size?: number };
const miniSvg = (d: string) =>
  function MiniIcon({ size = 18 }: MiniIconProps) {
    return (
      <svg
        width={size}
        height={size}
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth={2}
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden
      >
        <path d={d} />
      </svg>
    );
  };

const BellIcon = miniSvg("M18 8a6 6 0 1 0-12 0c0 7-3 9-3 9h18s-3-2-3-9M13.73 21a2 2 0 0 1-3.46 0");
const ChartIcon = miniSvg("M18 20V10M12 20V4M6 20v-6");
const ClockIcon = miniSvg("M12 2a10 10 0 1 0 10 10A10 10 0 0 0 12 2zM12 6v6l4 2");
const UsersIcon = miniSvg("M17 21v-2a4 4 0 0 0-4-4H5a4 4 0 0 0-4 4v2M9 7a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM23 21v-2a4 4 0 0 0-3-3.87M16 3.13a4 4 0 0 1 0 7.75");
const DevicesIcon = miniSvg("M4 6a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6zM8 20h8M12 16v4");

const NAV = [
  { to: "/", label: "Home", icon: HomeIcon, end: true },
  { to: "/search", label: "Search", icon: SearchIcon },
  { to: "/queue", label: "Queue", icon: QueueIcon },
  { to: "/playlists", label: "Playlists", icon: ListIcon },
  { to: "/library", label: "Library", icon: LibraryIcon },
  { to: "/settings", label: "Settings", icon: SettingsIcon },
];

const DISCOVER_NAV = [
  { to: "/whats-new", label: "What's New", icon: BellIcon },
  { to: "/stats", label: "Recap", icon: ChartIcon },
  { to: "/history", label: "History", icon: ClockIcon },
  { to: "/social", label: "Jam & Collab", icon: UsersIcon },
];

function Login({ onDone }: { onDone: () => void }) {
  const [token, setToken] = useState("");
  const [err, setErr] = useState("");
  return (
    <div className="login">
      <img src="/icon.svg" width={72} height={72} alt="" />
      <h1>YTP Music</h1>
      <form
        onSubmit={async (e) => {
          e.preventDefault();
          try {
            await api.login(token);
            saveToken(token); // also sent as a header (cookies don't travel over the in-page tailnet)
            onDone();
          } catch {
            setErr("Wrong access token");
          }
        }}
      >
        <input className="input" type="password" placeholder="Access token" value={token} onChange={(e) => setToken(e.target.value)} autoFocus />
        <button className="btn" type="submit">
          Unlock
        </button>
        {err && <p className="error">{err}</p>}
      </form>
    </div>
  );
}

/** Slim, non-blocking notice shown while there's no working connection to the server. */
function ConnectionBanner() {
  const ready = useTransportReady();
  const conn = useConnection((s) => s.conn);
  const directAvailable = useConnection((s) => s.directAvailable);
  const phase = useTailnet((s) => s.phase);
  const { pathname } = useLocation();
  if (ready || pathname === "/settings") return null;
  if (!conn && directAvailable === null) return null; // still probing

  let text = "Your ytp server isn't reachable from this address.";
  if (conn?.mode === "tailnet") {
    if (phase === "loading" || phase === "starting") text = "Connecting to your tailnet…";
    else if (phase === "needs-login") text = "Tailscale sign-in needed.";
    else if (phase === "needs-approval") text = "Waiting for this device to be approved in Tailscale.";
    else if (phase === "error") text = "Couldn't start Tailscale.";
  }
  const connecting = conn?.mode === "tailnet" && (phase === "loading" || phase === "starting");
  return (
    <div className="conn-banner">
      <span>{text}</span>
      {!connecting && (
        <Link to="/settings#connection" className="btn small">
          Set up connection
        </Link>
      )}
    </div>
  );
}

export default function App() {
  const nav = useNavigate();
  const ready = useTransportReady();
  const conn = useConnection((s) => s.conn);
  const [auth, setAuth] = useState<"unknown" | "ok" | "needed">("unknown");
  const openConnect = useStore((s) => s.openConnect);
  const devices = useConnect((s) => s.devices);
  const selfDeviceId = useConnect((s) => s.deviceId);
  const otherDevices = devices.filter((d) => d.deviceId !== selfDeviceId).length;
  const prevVolRef = useRef(1);

  // Direct if the page's own address reaches the server, otherwise the Tailscale fallback.
  // Runs in the background and keeps re-checking; the UI never waits on it.
  useEffect(() => {
    watchConnection();
  }, []);

  // Once connected, check the (optional) access token.
  useEffect(() => {
    if (!ready) return;
    api
      .authCheck()
      .then((r) => setAuth(r.authenticated ? "ok" : "needed"))
      .catch(() => setAuth("ok"));
    const onUnauth = () => setAuth("needed");
    window.addEventListener("ytp:unauthorized", onUnauth);
    return () => window.removeEventListener("ytp:unauthorized", onUnauth);
  }, [ready, conn]);

  const online = ready && auth === "ok";
  const profile = useProfile((s) => s.active);
  useEffect(() => {
    if (online) {
      initPlayer();
      loadProfile();
      loadLibraryIds();
      fetchStatus().catch(() => {});
      startConnect();
      return () => stopConnect();
    }
  }, [online]);

  // Global Desktop Keyboard Shortcuts
  useEffect(() => {
    if (auth === "needed") return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.metaKey || e.ctrlKey) return;
      const target = e.target as HTMLElement | null;
      const tag = target?.tagName ?? "";
      const isEditable =
        tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || Boolean(target?.isContentEditable);

      if (e.key === "Escape") {
        const s = useStore.getState();
        const anySheet = Boolean(
          s.menuTrack ||
            s.playlistPickerTracks ||
            s.plexMatchTrack ||
            s.audioEffectsOpen ||
            s.sleepTimerOpen ||
            s.connectOpen ||
            s.trackInfoOf ||
            s.artworkPickerOf ||
            s.lyricsShareOf,
        );
        if (!anySheet && s.nowPlayingOpen) {
          s.setNowPlaying(false);
        }
        return;
      }

      if (isEditable) return;

      if ((e.key === " " || e.code === "Space") && !e.altKey) {
        e.preventDefault();
        toggle();
        return;
      }

      if ((e.shiftKey || e.altKey) && e.key === "ArrowRight") {
        e.preventDefault();
        next();
        return;
      }

      if ((e.shiftKey || e.altKey) && e.key === "ArrowLeft") {
        e.preventDefault();
        previous();
        return;
      }

      if (!e.shiftKey && !e.altKey && (e.key === "ArrowRight" || e.key === "ArrowLeft")) {
        const isSliderOrButton =
          tag === "BUTTON" ||
          target?.getAttribute("role") === "slider" ||
          Boolean(target?.closest('[role="slider"]'));
        if (isSliderOrButton) return;
        e.preventDefault();
        const cur = useStore.getState().position;
        seek(cur + (e.key === "ArrowRight" ? 5 : -5));
        return;
      }

      if ((e.key === "m" || e.key === "M") && !e.altKey) {
        const vol = useStore.getState().volume;
        if (vol > 0) {
          prevVolRef.current = vol;
          setVolume(0);
        } else {
          setVolume(prevVolRef.current > 0 ? prevVolRef.current : 1);
        }
        return;
      }

      if (e.key === "/" && !e.altKey) {
        e.preventDefault();
        nav("/search");
        setTimeout(() => {
          const inp = document.querySelector<HTMLInputElement>(
            'input[data-search-input="true"], input[type="search"]',
          );
          inp?.focus();
          inp?.select();
        }, 40);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [auth, nav]);

  if (auth === "needed") return <Login onDone={() => setAuth("ok")} />;

  return (
    <div className="app">
      <nav className="sidebar">
        <div className="brand">
          <img src="/icon.svg" width={28} height={28} alt="" /> YTP
        </div>
        {NAV.map(({ to, label, icon: Icon, end }) => (
          <NavLink key={to} to={to} end={end} className="nav-link">
            <Icon size={20} /> <span>{label}</span>
          </NavLink>
        ))}
        <div
          style={{
            marginTop: 8,
            paddingTop: 8,
            borderTop: "1px solid var(--border, var(--line))",
            display: "flex",
            flexDirection: "column",
            gap: 1,
          }}
        >
          {DISCOVER_NAV.map(({ to, label, icon: Icon }) => (
            <NavLink
              key={to}
              to={to}
              className="nav-link"
              style={{ padding: "7px 12px", fontSize: 13 }}
            >
              <Icon size={17} /> <span>{label}</span>
            </NavLink>
          ))}
        </div>
        {online && (
          <div className="sidebar-foot" style={{ display: "flex", flexDirection: "column", gap: 6 }}>
            <button
              type="button"
              className="nav-link"
              onClick={openConnect}
              style={{ padding: "7px 10px", fontSize: 13, width: "100%", textAlign: "left" }}
              title="Connected devices & playback handoff"
            >
              <DevicesIcon size={17} />
              <span style={{ flex: 1 }}>Devices</span>
              {otherDevices > 0 && (
                <span
                  className="pill on"
                  style={{ fontSize: 11, padding: "1px 7px", lineHeight: 1.3 }}
                >
                  {otherDevices}
                </span>
              )}
            </button>
            <ProfileToggle />
          </div>
        )}
      </nav>
      {/* Remount pages (refetch everything) when the connection or listener profile changes. */}
      <main className="content" key={online ? `online-${conn?.mode}-${profile}` : "offline"}>
        <ConnectionBanner />
        <Routes>
          <Route path="/" element={<Home />} />
          <Route path="/search" element={<Search />} />
          <Route path="/collection/:id" element={<Collection />} />
          <Route path="/artist" element={<ArtistByName />} />
          <Route path="/artist/:id" element={<Artist />} />
          <Route path="/browse/:id" element={<BrowseGrid />} />
          <Route path="/queue" element={<QueuePage />} />
          <Route path="/playlists" element={<PlaylistsPage />} />
          <Route path="/playlists/:id" element={<PlaylistDetail />} />
          <Route path="/spotify/:id" element={<SpotifyPlaylistPage />} />
          <Route path="/scrobble-playlist/:id" element={<ScrobblePlaylistPage />} />
          <Route path="/library" element={<Library />} />
          <Route path="/settings" element={<Settings />} />
          <Route path="/stats" element={<StatsRecap />} />
          <Route path="/history" element={<HistoryPage />} />
          <Route path="/whats-new" element={<WhatsNew />} />
          <Route path="/social" element={<SocialHub />} />
          <Route path="/oauth/:provider" element={<OAuthReturn />} />
        </Routes>
      </main>
      <PlayerBar />
      <nav className="bottom-nav">
        {NAV.filter((n) => n.to !== "/playlists").map(({ to, label, icon: Icon, end }) => (
          <NavLink key={to} to={to} end={end} className="nav-link">
            <Icon size={22} />
            <span>{label}</span>
          </NavLink>
        ))}
      </nav>
      <NowPlaying />
      <TrackMenu />
      <PlaylistPicker />
      <AudioSourceSheet />
      <Toast />
    </div>
  );
}
