import { useCallback, useEffect, useRef, useState } from "react";
import { useSearchParams } from "react-router-dom";
import QRCode from "qrcode";
import {
  api,
  SOURCE_LABELS,
  type BackupData,
  type ContentFilter,
  type PlexServer,
  type Prefs,
  type ScrobbleFeatures,
  type ScrobbleTargetStatus,
  type SourceId,
  type SourcePref,
  type Status,
  type YtLog,
  type YtLogWindow,
} from "../lib/api";
import { fetchStatus, youtubeOn } from "../lib/serverStatus";
import {
  canKeepFolder,
  canPickFolder,
  forgetFolder,
  pickFolder,
  reconnectFolder,
  rescanFolder,
  useMusicFolder,
  type FolderState,
} from "../lib/localFolder";
import { APP_BUILT_AT, APP_COMMIT, APP_DIRTY } from "../lib/buildInfo";
import { ChevronDown, ChevronUp, CloseIcon } from "../components/Icons";
import { useStore } from "../lib/store";
import { tailnetLogout, useTailnet } from "../lib/tailnet";
import {
  detectConnection,
  rememberServerStatus,
  setTailnetConfig,
  useConnection,
  useTransportReady,
} from "../lib/transport";
import TailnetSetup from "../components/TailnetSetup";
import ProfileToggle from "../components/ProfileToggle";
import { resetFresh, useProfile } from "../lib/profile";
import { CROSSFADE_MAX, crossfadeSupported, getCrossfade, playbackMode, setCrossfade } from "../lib/player";
import { getQualityPref, setQualityPref, type QualityPref } from "../lib/quality";
import {
  ARTWORK_SOURCE_LABELS,
  DEFAULT_ARTWORK_SOURCES,
  setArtworkSources,
  useArtworkSources,
  type ArtworkSourceId,
  type ArtworkSourcePref,
} from "../lib/artworkOverrides";
import { useConnect } from "../lib/connect";
import {
  clearAllDownloads,
  isOfflineStorageSupported,
  setOfflineMode,
  useOfflineDownloads,
} from "../lib/offlineDownloads";

function Section({
  title,
  state,
  id,
  children,
}: {
  title: string;
  state?: "ok" | "off" | "warn";
  id?: string;
  children: React.ReactNode;
}) {
  return (
    <section className="panel" id={id}>
      <h2>
        {state && <span className={`dot ${state}`} />} {title}
      </h2>
      {children}
    </section>
  );
}

const GOOGLE_SIGN_IN =
  "https://accounts.google.com/ServiceLogin?service=youtube&passive=true&continue=" +
  encodeURIComponent("https://music.youtube.com/");

const BROWSER_NAMES: Record<string, string> = {
  firefox: "Firefox",
  chrome: "Chrome",
  chromium: "Chromium",
  brave: "Brave",
  edge: "Edge",
  vivaldi: "Vivaldi",
  opera: "Opera",
};
const browserName = (source?: string | null) => {
  const b = source?.startsWith("browser:") ? source.slice(8).split(":")[0] : null;
  return b ? (BROWSER_NAMES[b] ?? b) : null;
};

function ago(ts?: number | null) {
  if (!ts) return "";
  const m = Math.round((Date.now() / 1000 - ts) / 60);
  return m < 1 ? "just now" : m < 60 ? `${m} min ago` : m < 1440 ? `${Math.round(m / 60)} h ago` : `${Math.round(m / 1440)} d ago`;
}

function formatBytes(bytes: number): string {
  if (bytes >= 1e9) return `${(bytes / 1e9).toFixed(2)} GB`;
  if (bytes >= 1e6) return `${(bytes / 1e6).toFixed(1)} MB`;
  if (bytes >= 1e3) return `${Math.round(bytes / 1e3)} KB`;
  return `${bytes} B`;
}

function YouTubeMusic({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const yt = status.ytmusic;
  const [cookie, setCookie] = useState("");
  const [busy, setBusy] = useState<"import" | "paste" | "sync" | null>(null);
  const [opened, setOpened] = useState(false);
  const [keepInSync, setKeepInSync] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const autoTried = useRef(false);
  const onServerComputer = ["localhost", "127.0.0.1", "[::1]"].includes(location.hostname);
  const serverBrowser = yt.signinBrowserUrl || null;

  const importFromBrowser = async (quiet = false) => {
    setBusy("import");
    setError(null);
    try {
      const r = await api.importYtFromBrowser(keepInSync);
      toast(`Signed in to YouTube Music as ${r.account} (from ${BROWSER_NAMES[r.browser.split(":")[0]] ?? r.browser})`);
      setOpened(false);
      reload();
    } catch (e) {
      if (!quiet) setError((e as Error).message);
    } finally {
      setBusy(null);
    }
  };

  useEffect(() => {
    if (!opened) return;
    const onVisible = () => {
      if (document.visibilityState === "visible" && !autoTried.current) {
        autoTried.current = true;
        importFromBrowser(true);
      }
    };
    document.addEventListener("visibilitychange", onVisible);
    return () => document.removeEventListener("visibilitychange", onVisible);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [opened]);

  if (!youtubeOn(status)) {
    return (
      <Section title="YouTube Music" state="off">
        <p className="muted small">
          YouTube is turned off in Audio sources above, so the app doesn't use YouTube Music: search, the home feed and radio
          come from your libraries.
        </p>
        {yt.authenticated && (
          <div className="row gap wrap">
            <span className="small">Signed in{yt.account ? <> as <strong>{yt.account}</strong></> : null} (not used while off).</span>
            <button className="btn ghost small danger" onClick={() => api.deleteYtCookie().then(reload)}>
              Sign out
            </button>
          </div>
        )}
      </Section>
    );
  }

  const synced = browserName(yt.source);

  return (
    <Section title="YouTube Music" state={yt.authenticated ? "ok" : "warn"}>
      <p className="muted small">
        Search, radio and public playlists work without an account. Signing in adds your personalised home feed, liked songs
        import, and reporting plays to your YouTube history.
      </p>

      {yt.authenticated && !yt.activeNow && (
        <p className="small warn-text">Not used right now — Fresh start is on, so YouTube sees a brand-new anonymous listener.</p>
      )}
      {yt.authenticated ? (
        <>
          <p className="small">
            Signed in{yt.account ? <> as <strong>{yt.account}</strong></> : null}
            {synced ? (
              <>
                {" "}
                · kept in sync with {synced} on the server computer
                {yt.syncedAt ? ` (checked ${ago(yt.syncedAt)})` : ""}
              </>
            ) : (
              " · from a pasted cookie"
            )}
            .
          </p>
          {synced && yt.syncError && (
            <p className="small muted">
              Couldn't refresh it from {synced} on this server ({yt.syncError}). That's fine while it keeps working: the saved
              sign-in is still used, and YouTube rejecting it is what would need a new sign-in.
            </p>
          )}
          {serverBrowser && (yt.syncError || yt.expiredSince) && (
            <p className="small">
              To fix it, open the server's browser, sign in at music.youtube.com there, then quit the browser from its menu (it
              reopens by itself; quitting saves the sign-in) and press Sync now.
            </p>
          )}
          <div className="row gap wrap">
            {serverBrowser && (yt.syncError || yt.expiredSince) && (
              <a className="btn small" href={serverBrowser} target="_blank" rel="noreferrer">
                Open the server's browser
              </a>
            )}
            {synced && (
              <button
                className="btn ghost small"
                disabled={busy === "sync"}
                onClick={async () => {
                  setBusy("sync");
                  try {
                    await api.syncYt();
                    toast("Sign-in refreshed");
                    reload();
                  } catch (e) {
                    toast((e as Error).message);
                  } finally {
                    setBusy(null);
                  }
                }}
              >
                {busy === "sync" ? "Syncing…" : "Sync now"}
              </button>
            )}
            <button className="btn ghost small danger" onClick={() => api.deleteYtCookie().then(reload)}>
              Sign out
            </button>
          </div>
        </>
      ) : (
        <>
          <div className="setup-step">
            {!onServerComputer && !serverBrowser && (
              <p className="small warn-text">
                Do this on the computer that runs the server: the server picks up the sign-in from that computer's browser.
              </p>
            )}
            <div className="row gap wrap">
              <a
                className="btn"
                href={serverBrowser ?? GOOGLE_SIGN_IN}
                target="_blank"
                rel="noreferrer"
                onClick={() => {
                  autoTried.current = false;
                  setOpened(true);
                }}
              >
                {serverBrowser ? "Open the server's browser" : "Sign in with Google"}
              </a>
              <button className="btn ghost" disabled={busy === "import"} onClick={() => importFromBrowser()}>
                {busy === "import" ? "Looking for your sign-in…" : opened ? "I've signed in — finish" : "Already signed in? Import"}
              </button>
            </div>
            <p className="muted small">
              {serverBrowser
                ? opened
                  ? "In the server's browser, sign in at music.youtube.com, then quit it from its menu (it reopens by itself; quitting saves the sign-in). Come back here — this finishes automatically."
                  : "Opens the server's own browser in a new tab (it asks for its own password first). Sign in to YouTube Music there; the server reads the sign-in from it and keeps it fresh."
                : opened
                  ? "Sign in on the Google page that opened, then come back here — this finishes automatically."
                  : "Opens Google's sign-in page in a new tab. Afterwards the server reads your YouTube sign-in from this computer's browser (Firefox, Chrome, Chromium, Brave, Edge, Vivaldi or Opera)."}
            </p>
            <label className="switch">
              <input type="checkbox" checked={keepInSync} onChange={(e) => setKeepInSync(e.target.checked)} />
              <span>Keep in sync with the browser (so the sign-in doesn't expire)</span>
            </label>
            {error && <p className="error small">{error}</p>}
          </div>

          <details className="small">
            <summary className="muted">Or paste a cookie instead (e.g. from another computer)</summary>
            <ol className="muted">
              <li>Open music.youtube.com in a desktop browser while signed in.</li>
              <li>Open DevTools → Network, click any request to music.youtube.com/youtubei/v1/…</li>
              <li>In Request Headers, copy the full value of the <code>cookie</code> header and paste it here.</li>
            </ol>
            <textarea
              className="input"
              rows={3}
              placeholder="VISITOR_INFO1_LIVE=…; SAPISID=…; __Secure-3PAPISID=…"
              value={cookie}
              onChange={(e) => setCookie(e.target.value)}
            />
            <button
              className="btn ghost"
              disabled={!cookie.trim() || busy === "paste"}
              onClick={async () => {
                setBusy("paste");
                try {
                  const r = await api.setYtCookie(cookie);
                  setCookie("");
                  toast(r.account ? `Signed in as ${r.account}` : "YouTube Music connected");
                  reload();
                } catch (e) {
                  toast((e as Error).message);
                } finally {
                  setBusy(null);
                }
              }}
            >
              {busy === "paste" ? "Checking…" : "Save cookie"}
            </button>
          </details>
          <p className="muted small">Your sign-in is stored only on your server.</p>
        </>
      )}
    </Section>
  );
}

function Plex({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [pin, setPin] = useState<{ id: number; code: string; authUrl: string } | null>(null);
  const [servers, setServers] = useState<PlexServer[] | null>(null);
  const [manual, setManual] = useState({ url: "", token: "" });

  useEffect(() => {
    if (!pin) return;
    const t = setInterval(async () => {
      try {
        if ((await api.plexPinCheck(pin.id)).authorized) {
          setPin(null);
          setServers(await api.plexServers());
          reload();
        }
      } catch {
        /* keep polling */
      }
    }, 2000);
    return () => clearInterval(t);
  }, [pin, reload]);

  useEffect(() => {
    if (status.plex.loggedIn && !status.plex.connected) api.plexServers().then(setServers).catch(() => {});
  }, [status.plex.loggedIn, status.plex.connected]);

  const choose = async (uri: string, token: string) => {
    try {
      await api.plexSetServer(uri, token);
      toast("Plex server connected");
      setServers(null);
      reload();
    } catch (e) {
      toast((e as Error).message);
    }
  };

  return (
    <Section title="Plex / Plexamp" state={status.plex.connected ? "ok" : "off"}>
      <p className="muted small">
        When a track also exists in your Plex music library, it can play from Plex (lossless if your files are), in the
        order set in Audio sources.
      </p>
      {status.plex.connected ? (
        <div className="row gap wrap">
          <span className="small">{status.plex.url}</span>
          <button className="btn ghost small" onClick={() => api.plexServers().then(setServers).catch((e) => toast(e.message))}>
            Change server
          </button>
          <button className="btn ghost small danger" onClick={() => api.plexDisconnect().then(reload)}>
            Disconnect
          </button>
        </div>
      ) : (
        !pin && (
          <button
            className="btn"
            onClick={async () => {
              try {
                const p = await api.plexPin();
                setPin(p);
                window.open(p.authUrl, "_blank", "noopener");
              } catch (e) {
                toast((e as Error).message);
              }
            }}
          >
            Sign in with Plex
          </button>
        )
      )}
      {pin && (
        <p className="small">
          Waiting for approval… If no window opened, <a href={pin.authUrl} target="_blank" rel="noreferrer">open plex.tv</a>.
        </p>
      )}
      {servers && (
        <div className="server-list">
          {servers.map((s) => (
            <div key={s.clientIdentifier} className="server">
              <strong>{s.name}</strong> {s.owned ? "" : <span className="muted small">(shared)</span>}
              {s.connections.map((c) => (
                <button key={c.uri} className="btn ghost small conn" onClick={() => choose(c.uri, s.accessToken)}>
                  {c.local ? "Local" : c.relay ? "Relay" : "Remote"} · {c.uri.replace(/^https?:\/\//, "").slice(0, 48)}
                </button>
              ))}
            </div>
          ))}
          {servers.length === 0 && <p className="muted small">No servers found on this account.</p>}
        </div>
      )}
      <details className="small">
        <summary className="muted">Manual connection</summary>
        <div className="row gap wrap">
          <input className="input grow" placeholder="http://192.168.1.10:32400" value={manual.url} onChange={(e) => setManual({ ...manual, url: e.target.value })} />
          <input className="input grow" placeholder="X-Plex-Token" value={manual.token} onChange={(e) => setManual({ ...manual, token: e.target.value })} />
          <button className="btn" disabled={!manual.url || !manual.token} onClick={() => choose(manual.url, manual.token)}>
            Connect
          </button>
        </div>
      </details>
    </Section>
  );
}

const toSecs = (ts?: number | null) => (ts ? (ts > 1e12 ? Math.round(ts / 1000) : ts) : null);

const SOURCE_DEFAULTS: SourcePref[] = [
  { id: "plex", on: true },
  { id: "jellyfin", on: true },
  { id: "local", on: true },
  { id: "youtube", on: true },
];

function normalizeSources(list?: SourcePref[] | null): SourcePref[] {
  const out = (list ?? []).filter(
    (p, i, all) => SOURCE_DEFAULTS.some((d) => d.id === p.id) && all.findIndex((q) => q.id === p.id) === i,
  );
  for (const d of SOURCE_DEFAULTS) if (!out.some((p) => p.id === d.id)) out.push({ ...d });
  return out;
}

const plural = (n: number, one: string, many = `${one}s`) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

function sourceState(id: SourceId, s: Status, folder: FolderState): { text: string; ready: boolean } {
  switch (id) {
    case "plex":
      return s.plex.connected
        ? { text: `Connected${s.plex.url ? ` · ${s.plex.url}` : ""}`, ready: true }
        : { text: "Not connected (see Plex below)", ready: false };
    case "jellyfin": {
      const jf = s.jellyfin;
      return jf?.connected
        ? { text: `Connected to ${jf.serverName ?? jf.url ?? "Jellyfin"}${jf.user ? ` as ${jf.user}` : ""}`, ready: true }
        : { text: "Not connected (see Jellyfin below)", ready: false };
    }
    case "local": {
      if (folder.state === "none") return { text: "No folder on this device (see Music folder below)", ready: false };
      if (folder.state === "permission") return { text: "Needs a click to read the folder again (see Music folder below)", ready: false };
      if (folder.state === "repick") return { text: "Pick the folder again for this visit (see Music folder below)", ready: false };
      if (folder.scanning) return { text: `Scanning… ${plural(folder.scanned, "file")} so far`, ready: true };
      return { text: `${plural(folder.tracks, "track")} in “${folder.name}” on this device`, ready: folder.tracks > 0 };
    }
    case "youtube": {
      const y = s.ytmusic;
      return {
        text: y.authenticated ? `Signed in${y.account ? ` as ${y.account}` : ""}` : "Not signed in (anonymous)",
        ready: true,
      };
    }
  }
}

function AudioSources({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [list, setList] = useState(() => normalizeSources(status.prefs.sources));
  useEffect(() => setList(normalizeSources(status.prefs.sources)), [status.prefs.sources]);
  const listRef = useRef<HTMLOListElement>(null);
  const focusAfter = useRef<{ id: SourceId; dir: "up" | "down" } | null>(null);
  useEffect(() => {
    const f = focusAfter.current;
    if (!f) return;
    focusAfter.current = null;
    const btn = (dir: string) => listRef.current?.querySelector<HTMLButtonElement>(`[data-move="${f.id}-${dir}"]`);
    const el = btn(f.dir);
    (el && !el.disabled ? el : btn(f.dir === "up" ? "down" : "up"))?.focus();
  }, [list]);

  const save = async (next: SourcePref[]) => {
    const prev = list;
    setList(next);
    try {
      await api.setPrefs({ ...status.prefs, sources: next });
      reload();
    } catch (e) {
      setList(prev);
      toast((e as Error).message);
    }
  };
  const move = (i: number, d: -1 | 1) => {
    const j = i + d;
    if (j < 0 || j >= list.length) return;
    const next = [...list];
    [next[i], next[j]] = [next[j], next[i]];
    focusAfter.current = { id: list[i].id, dir: d < 0 ? "up" : "down" };
    save(next);
  };

  const folder = useMusicFolder();
  const states = Object.fromEntries(list.map((p) => [p.id, sourceState(p.id, status, folder)])) as Record<SourceId, { text: string; ready: boolean }>;
  const anyOn = list.some((p) => p.on);
  const anyUsable = list.some((p) => p.on && states[p.id].ready);
  const ytOff = !list.find((p) => p.id === "youtube")?.on;

  return (
    <Section title="Audio sources" state={anyUsable ? "ok" : "warn"} id="sources">
      <p className="muted small">
        For each song the app tries these from top to bottom and plays the first one that has it. YouTube includes the
        server's MP3 copies of YouTube plays. With YouTube off the app uses only your libraries: no YouTube search, home feed
        or radio — those come from your libraries instead.
      </p>
      <ol className="source-list" ref={listRef}>
        {list.map((p, i) => {
          const name = SOURCE_LABELS[p.id];
          const st = states[p.id];
          return (
            <li key={p.id} className={`source-row ${p.on ? "" : "off"}`}>
              <span className="source-rank" aria-hidden>
                {i + 1}
              </span>
              <div className="source-text">
                <div className="source-name">{name}</div>
                <div className={`source-state ${p.on && !st.ready ? "warn-text" : ""}`}>{p.on ? st.text : `Off · ${st.text}`}</div>
              </div>
              <div className="source-move">
                <button
                  className="icon-btn"
                  data-move={`${p.id}-up`}
                  disabled={i === 0}
                  onClick={() => move(i, -1)}
                  aria-label={`Move ${name} up`}
                  title="Move up"
                >
                  <ChevronUp size={20} />
                </button>
                <button
                  className="icon-btn"
                  data-move={`${p.id}-down`}
                  disabled={i === list.length - 1}
                  onClick={() => move(i, 1)}
                  aria-label={`Move ${name} down`}
                  title="Move down"
                >
                  <ChevronDown size={20} />
                </button>
              </div>
              <label className="switch" title={p.on ? `Turn ${name} off` : `Turn ${name} on`}>
                <input
                  type="checkbox"
                  checked={p.on}
                  aria-label={`Use ${name}`}
                  onChange={(e) => save(list.map((q) => (q.id === p.id ? { ...q, on: e.target.checked } : q)))}
                />
              </label>
            </li>
          );
        })}
      </ol>
      {!anyOn ? (
        <p className="small warn-text">Everything is off, so nothing can play.</p>
      ) : !anyUsable ? (
        <p className="small warn-text">None of the sources that are on is set up yet, so nothing can play.</p>
      ) : ytOff ? (
        <p className="small muted">YouTube is off: nothing is sent to YouTube, and songs only play when one of your libraries has them.</p>
      ) : null}
    </Section>
  );
}

function Jellyfin({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const jf = status.jellyfin;
  const [form, setForm] = useState({ url: "", username: "", password: "" });
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const connect = async () => {
    setBusy(true);
    setError(null);
    try {
      const info = await api.jellyfin.connect(form.url.trim(), form.username.trim(), form.password);
      setForm({ url: "", username: "", password: "" });
      toast(`Connected to ${info.serverName ?? "Jellyfin"}`);
      reload();
    } catch (e) {
      setError((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <Section title="Jellyfin" state={jf?.connected ? "ok" : "off"} id="jellyfin">
      <p className="muted small">
        Like Plex: when a song is also in your Jellyfin music library, it can play from there (lossless if your files are).
      </p>
      {jf?.connected ? (
        <div className="row gap wrap">
          <span className="small">
            <strong>{jf.serverName ?? "Jellyfin"}</strong>
            {jf.user ? <> as {jf.user}</> : null}
            {jf.url ? <span className="muted"> · {jf.url}</span> : null}
          </span>
          <button
            className="btn ghost small danger"
            onClick={() =>
              api.jellyfin
                .disconnect()
                .then(reload)
                .catch((e) => toast((e as Error).message))
            }
          >
            Disconnect
          </button>
        </div>
      ) : (
        <form
          className="row gap wrap"
          onSubmit={(e) => {
            e.preventDefault();
            connect();
          }}
        >
          <input
            className="input grow"
            placeholder="Server URL, e.g. http://192.168.1.10:8096"
            aria-label="Jellyfin server URL"
            inputMode="url"
            autoComplete="url"
            value={form.url}
            onChange={(e) => setForm({ ...form, url: e.target.value })}
          />
          <input
            className="input grow"
            placeholder="Username"
            aria-label="Jellyfin username"
            autoComplete="username"
            value={form.username}
            onChange={(e) => setForm({ ...form, username: e.target.value })}
          />
          <input
            className="input grow"
            type="password"
            placeholder="Password"
            aria-label="Jellyfin password"
            autoComplete="current-password"
            value={form.password}
            onChange={(e) => setForm({ ...form, password: e.target.value })}
          />
          <button className="btn" type="submit" disabled={busy || !form.url.trim() || !form.username.trim()}>
            {busy ? "Connecting…" : "Connect"}
          </button>
        </form>
      )}
      {error && <p className="error small">{error}</p>}
      {!jf?.connected && <p className="muted small">The sign-in is stored only on your server.</p>}
    </Section>
  );
}

function MusicFolder() {
  const toast = useStore((s) => s.toastMsg);
  const f = useMusicFolder();
  const [busy, setBusy] = useState(false);
  const run = async (fn: () => Promise<void>, done?: string) => {
    setBusy(true);
    try {
      await fn();
      if (done) toast(done);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setBusy(false);
    }
  };
  const last = toSecs(f.lastScanAt);

  return (
    <Section title="Music folder" state={f.error ? "warn" : f.state === "ready" ? "ok" : f.state === "none" ? "off" : "warn"} id="music-folder">
      <p className="muted small">
        A folder of music on this device (this browser): the app reads the files in it and all its subfolders (tags, length,
        cover art) and keeps the list here. Songs that match play straight from the files. Other devices have their own
        folder, or none.
      </p>
      {!canPickFolder ? (
        <p className="notice small">This browser can't open folders. Use Chrome or Edge on a computer.</p>
      ) : (
        <>
          {!canKeepFolder && (
            <p className="muted small">
              This browser can't keep the folder between visits: pick it again each time (the list of songs is kept). Chrome
              and Edge on a computer keep it.
            </p>
          )}
          {f.name && (
            <p className="small">
              <strong>{f.name}</strong>
              {f.scanning
                ? ` · scanning… ${plural(f.scanned, "file")} looked at so far`
                : ` · ${plural(f.tracks, "track")}${last ? ` · last scanned ${ago(last)}` : ""}`}
            </p>
          )}
          {f.state === "permission" && <p className="notice small">The browser needs your OK to read the folder again.</p>}
          {f.state === "repick" && <p className="notice small">Pick the folder again to play from it on this visit.</p>}
          <div className="row gap wrap">
            {f.state === "permission" && (
              <button className="btn" disabled={busy} onClick={() => run(reconnectFolder)}>
                Allow access
              </button>
            )}
            <button
              className={f.state === "none" || f.state === "repick" ? "btn" : "btn ghost"}
              disabled={busy || f.scanning}
              onClick={() => run(pickFolder)}
            >
              {f.state === "none" ? "Choose folder…" : f.state === "repick" ? "Pick folder again…" : "Choose another folder…"}
            </button>
            {f.state === "ready" && (
              <button className="btn ghost small" disabled={busy || f.scanning} onClick={() => run(rescanFolder)}>
                Rescan now
              </button>
            )}
            {f.state !== "none" && (
              <button
                className="btn ghost small"
                disabled={busy || f.scanning}
                onClick={() =>
                  confirm("Stop using this folder on this device? Its song list and your picks here are removed (the files stay).") &&
                  run(forgetFolder, "Music folder removed")
                }
              >
                Remove
              </button>
            )}
          </div>
        </>
      )}
      {f.error && <p className="error small">{f.error}</p>}
    </Section>
  );
}

const commitUrl = (hash: string) => `https://github.com/Person1080p/ytplayer/commit/${hash}`;

function BuildLine({ label, commit, dirty, builtAt }: { label: string; commit: string | null; dirty: boolean; builtAt: number | null }) {
  const at = toSecs(builtAt);
  return (
    <div className="small">
      {label}:{" "}
      {commit ? (
        <a href={commitUrl(commit)} target="_blank" rel="noreferrer">
          <code>{commit.slice(0, 7)}</code>
        </a>
      ) : (
        <span className="muted">unknown</span>
      )}
      {dirty && <span className="warn-text"> + local changes</span>}
      {at ? <span className="muted"> · built {new Date(at * 1000).toLocaleString()}</span> : null}
    </div>
  );
}

function Version({ status }: { status: Status }) {
  const v = status.version;
  const server = v?.commit ?? null;
  const app = APP_COMMIT;
  const differ = !!server && !!app && server !== app;
  const serverAt = toSecs(v?.builtAt);
  const appAt = toSecs(APP_BUILT_AT);
  const pageOlder = differ && serverAt != null && appAt != null ? appAt < serverAt : null;
  const away = useConnection((s) => s.conn?.mode === "tailnet");
  return (
    <Section title="Version" state={differ ? "warn" : server || app ? "ok" : undefined} id="version">
      <BuildLine label="Server" commit={server} dirty={!!v?.dirty} builtAt={v?.builtAt ?? null} />
      <BuildLine label="This page" commit={app} dirty={APP_DIRTY} builtAt={APP_BUILT_AT} />
      {differ ? (
        <p className="small warn-text">
          {pageOlder === false
            ? "This page is newer than the server: restart the server with the new build to match."
            : pageOlder
              ? "This page is older than the server: refresh the page to load the new version."
              : "This page and the server were built from different commits: refresh the page."}{" "}
          {pageOlder !== false &&
            (away ? (
              <span>It loads by itself the next time this device is on your home network.</span>
            ) : (
              <button className="link-btn" onClick={() => location.reload()}>
                Refresh now
              </button>
            ))}
        </p>
      ) : server && app ? (
        <p className="small muted">The page and the server are the same version.</p>
      ) : null}
    </Section>
  );
}

const FEATURE_LABELS: { key: keyof ScrobbleFeatures; label: string }[] = [
  { key: "scrobble", label: "Send scrobbles" },
  { key: "love", label: "♥ also loves" },
  { key: "lovesSync", label: "Daily loves sync" },
  { key: "playlists", label: "Playlists" },
  { key: "recommendations", label: "Recommendations & Home" },
];

const DEFAULT_FEATURES: ScrobbleFeatures = {
  scrobble: true,
  love: true,
  lovesSync: false,
  playlists: true,
  recommendations: true,
};

function ScrobblingHub({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [targets, setTargets] = useState<ScrobbleTargetStatus[]>([]);
  const [queuedCount, setQueuedCount] = useState(0);
  const [flushing, setFlushing] = useState(false);

  // Per-service credentials forms
  const [lfmKeys, setLfmKeys] = useState({ apiKey: "", apiSecret: "" });
  const [lbForm, setLbForm] = useState({ token: "", username: "" });
  const [libreForm, setLibreForm] = useState({ username: "", password: "" });
  const [customForm, setCustomForm] = useState({ endpoint: "", token: "", username: "" });
  const [busyId, setBusyId] = useState<string | null>(null);

  const loadTargets = useCallback(() => {
    api
      .scrobbleTargets()
      .then((res) => {
        setTargets(res.targets ?? []);
        setQueuedCount(res.queuedCount ?? 0);
        const lb = res.targets?.find((t) => t.id === "listenbrainz");
        if (lb?.username) setLbForm((f) => ({ ...f, username: f.username || lb.username || "" }));
        const libre = res.targets?.find((t) => t.id === "librefm");
        if (libre?.username) setLibreForm((f) => ({ ...f, username: f.username || libre.username || "" }));
        const cust = res.targets?.find((t) => t.id === "custom");
        if (cust) {
          setCustomForm((f) => ({
            ...f,
            endpoint: f.endpoint || cust.endpoint || "",
            username: f.username || cust.username || "",
          }));
        }
      })
      .catch(() => {});
  }, []);

  useEffect(() => {
    loadTargets();
  }, [loadTargets, status.lastfm.connected]);

  const byId = (id: string, fallbackName: string): ScrobbleTargetStatus =>
    targets.find((t) => t.id === id) ?? {
      id,
      name: fallbackName,
      connected: id === "lastfm" ? status.lastfm.connected : false,
      username: id === "lastfm" ? status.lastfm.username : null,
      endpoint: null,
      features: { ...DEFAULT_FEATURES },
    };

  const toggleFeature = async (target: ScrobbleTargetStatus, key: keyof ScrobbleFeatures, val: boolean) => {
    const nextFeatures = { ...target.features, [key]: val };
    setTargets((cur) => cur.map((t) => (t.id === target.id ? { ...t, features: nextFeatures } : t)));
    try {
      await api.updateScrobbleTarget(target.id, { features: nextFeatures });
      loadTargets();
    } catch (e) {
      toast((e as Error).message);
      loadTargets();
    }
  };

  const runImport = async (target: ScrobbleTargetStatus, kind: "loved" | "top" | "recent") => {
    try {
      await api.importScrobbleTarget(target.id, kind, status.prefs.importPace);
      toast(`Started ${target.name} ${kind} import`);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const disconnectTarget = async (id: string, name: string) => {
    setBusyId(id);
    try {
      if (id === "lastfm") {
        await api.lastfmDisconnect();
        reload();
      } else {
        await api.disconnectScrobbleTarget(id);
      }
      toast(`Disconnected ${name}`);
      loadTargets();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setBusyId(null);
    }
  };

  const saveTarget = async (
    id: string,
    name: string,
    body: Parameters<typeof api.updateScrobbleTarget>[1],
    onClear?: () => void,
  ) => {
    setBusyId(id);
    try {
      await api.updateScrobbleTarget(id, body);
      onClear?.();
      toast(`Connected ${name}`);
      loadTargets();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setBusyId(null);
    }
  };

  const flushQueue = async () => {
    setFlushing(true);
    try {
      const r = await api.flushScrobbleQueue();
      toast(`Flushed ${r.flushed} scrobble${r.flushed === 1 ? "" : "s"}${r.remaining ? ` (${r.remaining} remaining)` : ""}`);
      setQueuedCount(r.remaining);
      loadTargets();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setFlushing(false);
    }
  };

  const renderConnectedControls = (target: ScrobbleTargetStatus) => (
    <div className="scrobble-controls">
      <div className="scrobble-toggles">
        {FEATURE_LABELS.map(({ key, label }) => (
          <label key={key} className="switch">
            <input
              type="checkbox"
              checked={!!target.features?.[key]}
              onChange={(e) => toggleFeature(target, key, e.target.checked)}
            />
            <span>{label}</span>
          </label>
        ))}
      </div>
      <div className="row gap wrap" style={{ marginTop: 8 }}>
        <span className="small muted">Import:</span>
        <button className="btn ghost small" onClick={() => runImport(target, "loved")}>
          Loved
        </button>
        <button className="btn ghost small" onClick={() => runImport(target, "top")}>
          Top tracks
        </button>
        <button className="btn ghost small" onClick={() => runImport(target, "recent")}>
          Recent listens
        </button>
      </div>
    </div>
  );

  const lfm = byId("lastfm", "Last.fm");
  const lb = byId("listenbrainz", "ListenBrainz");
  const libre = byId("librefm", "Libre.fm");
  const custom = byId("custom", "Custom Server");
  const anyConnected = [lfm, lb, libre, custom].some((t) => t.connected);

  return (
    <Section title="Scrobbling" state={anyConnected ? "ok" : "off"} id="scrobbling">
      <p className="muted small">
        Scrobble plays, sync loves, import history, and power recommendations across Last.fm, ListenBrainz, Libre.fm, or
        a self-hosted Maloja / Koito / ListenBrainz-compatible server.
      </p>

      <div className="scrobble-grid">
        {/* Last.fm */}
        <div className="scrobble-card">
          <div className="row between wrap">
            <strong>
              <span className={`dot ${status.lastfm.connected ? "ok" : "off"}`} /> Last.fm
            </strong>
            {status.lastfm.connected && (
              <div className="row gap">
                <span className="small muted">{status.lastfm.username}</span>
                <button
                  className="btn ghost small danger"
                  disabled={busyId === "lastfm"}
                  onClick={() => disconnectTarget("lastfm", "Last.fm")}
                >
                  Disconnect
                </button>
              </div>
            )}
          </div>
          {!status.lastfm.configured && (
            <>
              <p className="small muted">
                Create an API account at{" "}
                <a href="https://www.last.fm/api/account/create" target="_blank" rel="noreferrer">
                  last.fm/api/account/create
                </a>{" "}
                (callback URL: <code>{location.origin}/oauth/lastfm</code>).
              </p>
              <div className="row gap wrap">
                <input
                  className="input grow"
                  placeholder="API key"
                  value={lfmKeys.apiKey}
                  onChange={(e) => setLfmKeys({ ...lfmKeys, apiKey: e.target.value })}
                />
                <input
                  className="input grow"
                  placeholder="Shared secret"
                  value={lfmKeys.apiSecret}
                  onChange={(e) => setLfmKeys({ ...lfmKeys, apiSecret: e.target.value })}
                />
                <button
                  className="btn small"
                  disabled={!lfmKeys.apiKey || !lfmKeys.apiSecret}
                  onClick={() => api.setLastfmKeys(lfmKeys.apiKey, lfmKeys.apiSecret).then(reload)}
                >
                  Save
                </button>
              </div>
            </>
          )}
          {status.lastfm.configured && !status.lastfm.connected && (
            <button
              className="btn small"
              onClick={async () => {
                try {
                  window.location.href = (await api.lastfmLogin(`${location.origin}/oauth/lastfm`)).url;
                } catch (e) {
                  toast((e as Error).message);
                }
              }}
            >
              Connect Last.fm
            </button>
          )}
          {status.lastfm.connected && renderConnectedControls(lfm)}
        </div>

        {/* ListenBrainz */}
        <div className="scrobble-card">
          <div className="row between wrap">
            <strong>
              <span className={`dot ${lb.connected ? "ok" : "off"}`} /> ListenBrainz
            </strong>
            {lb.connected && (
              <div className="row gap">
                <span className="small muted">{lb.username}</span>
                <button
                  className="btn ghost small danger"
                  disabled={busyId === "listenbrainz"}
                  onClick={() => disconnectTarget("listenbrainz", "ListenBrainz")}
                >
                  Disconnect
                </button>
              </div>
            )}
          </div>
          {!lb.connected ? (
            <form
              className="row gap wrap"
              onSubmit={(e) => {
                e.preventDefault();
                saveTarget("listenbrainz", "ListenBrainz", {
                  token: lbForm.token.trim(),
                  username: lbForm.username.trim() || undefined,
                }, () => setLbForm((f) => ({ ...f, token: "" })));
              }}
            >
              <input
                className="input grow"
                placeholder="User token"
                type="password"
                value={lbForm.token}
                onChange={(e) => setLbForm({ ...lbForm, token: e.target.value })}
              />
              <input
                className="input grow"
                placeholder="Username (optional)"
                value={lbForm.username}
                onChange={(e) => setLbForm({ ...lbForm, username: e.target.value })}
              />
              <button className="btn small" type="submit" disabled={busyId === "listenbrainz" || !lbForm.token.trim()}>
                {busyId === "listenbrainz" ? "Saving…" : "Connect"}
              </button>
            </form>
          ) : (
            renderConnectedControls(lb)
          )}
        </div>

        {/* Libre.fm */}
        <div className="scrobble-card">
          <div className="row between wrap">
            <strong>
              <span className={`dot ${libre.connected ? "ok" : "off"}`} /> Libre.fm
            </strong>
            {libre.connected && (
              <div className="row gap">
                <span className="small muted">{libre.username}</span>
                <button
                  className="btn ghost small danger"
                  disabled={busyId === "librefm"}
                  onClick={() => disconnectTarget("librefm", "Libre.fm")}
                >
                  Disconnect
                </button>
              </div>
            )}
          </div>
          {!libre.connected ? (
            <form
              className="row gap wrap"
              onSubmit={(e) => {
                e.preventDefault();
                saveTarget("librefm", "Libre.fm", {
                  username: libreForm.username.trim(),
                  password: libreForm.password,
                }, () => setLibreForm((f) => ({ ...f, password: "" })));
              }}
            >
              <input
                className="input grow"
                placeholder="Username"
                value={libreForm.username}
                onChange={(e) => setLibreForm({ ...libreForm, username: e.target.value })}
              />
              <input
                className="input grow"
                type="password"
                placeholder="Password"
                value={libreForm.password}
                onChange={(e) => setLibreForm({ ...libreForm, password: e.target.value })}
              />
              <button
                className="btn small"
                type="submit"
                disabled={busyId === "librefm" || !libreForm.username.trim() || !libreForm.password}
              >
                {busyId === "librefm" ? "Connecting…" : "Connect"}
              </button>
            </form>
          ) : (
            renderConnectedControls(libre)
          )}
        </div>

        {/* Custom Server */}
        <div className="scrobble-card">
          <div className="row between wrap">
            <strong>
              <span className={`dot ${custom.connected ? "ok" : "off"}`} /> Custom Server (Maloja / Koito / LB-compatible)
            </strong>
            {custom.connected && (
              <div className="row gap">
                <span className="small muted">
                  {custom.username ? `${custom.username} · ` : ""}
                  {custom.endpoint}
                </span>
                <button
                  className="btn ghost small danger"
                  disabled={busyId === "custom"}
                  onClick={() => disconnectTarget("custom", "Custom Server")}
                >
                  Disconnect
                </button>
              </div>
            )}
          </div>
          {!custom.connected ? (
            <form
              className="row gap wrap"
              onSubmit={(e) => {
                e.preventDefault();
                saveTarget("custom", "Custom Server", {
                  endpoint: customForm.endpoint.trim(),
                  token: customForm.token.trim(),
                  username: customForm.username.trim() || undefined,
                }, () => setCustomForm((f) => ({ ...f, token: "" })));
              }}
            >
              <input
                className="input grow"
                placeholder="Endpoint URL (e.g. http://192.168.1.10:42010)"
                value={customForm.endpoint}
                onChange={(e) => setCustomForm({ ...customForm, endpoint: e.target.value })}
              />
              <input
                className="input grow"
                type="password"
                placeholder="API token"
                value={customForm.token}
                onChange={(e) => setCustomForm({ ...customForm, token: e.target.value })}
              />
              <input
                className="input grow"
                placeholder="Username (optional)"
                value={customForm.username}
                onChange={(e) => setCustomForm({ ...customForm, username: e.target.value })}
              />
              <button
                className="btn small"
                type="submit"
                disabled={busyId === "custom" || !customForm.endpoint.trim() || !customForm.token.trim()}
              >
                {busyId === "custom" ? "Saving…" : "Connect"}
              </button>
            </form>
          ) : (
            renderConnectedControls(custom)
          )}
        </div>
      </div>

      {/* Retry queue footer */}
      <div className="row between wrap" style={{ marginTop: 12 }}>
        <span className="small muted">
          Queued scrobbles waiting for retry: <strong>{queuedCount}</strong>
        </span>
        <button className="btn ghost small" disabled={flushing || queuedCount === 0} onClick={flushQueue}>
          {flushing ? "Flushing…" : "Flush scrobble queue"}
        </button>
      </div>
    </Section>
  );
}

function ArtworkSourcesSection({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const localSources = useArtworkSources();
  const [clearing, setClearing] = useState(false);

  // Sync server prefs into local artwork sources store if server has an explicit list.
  const syncedRef = useRef(false);
  useEffect(() => {
    if (syncedRef.current || !status.prefs.artworkSources?.length) return;
    syncedRef.current = true;
    const enabled = new Set(status.prefs.artworkSources);
    const ordered: ArtworkSourcePref[] = [];
    for (const id of status.prefs.artworkSources) {
      if ((DEFAULT_ARTWORK_SOURCES as readonly string[]).includes(id)) {
        ordered.push({ id: id as ArtworkSourceId, on: true });
      }
    }
    for (const id of DEFAULT_ARTWORK_SOURCES) {
      if (!ordered.some((o) => o.id === id)) {
        ordered.push({ id, on: id === "youtube" ? true : enabled.has(id) });
      }
    }
    setArtworkSources(ordered);
  }, [status.prefs.artworkSources]);

  const persist = async (next: ArtworkSourcePref[]) => {
    setArtworkSources(next);
    try {
      await api.setPrefs({
        ...status.prefs,
        artworkSources: next.filter((s) => s.on).map((s) => s.id),
      });
      reload();
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const move = (i: number, d: -1 | 1) => {
    const j = i + d;
    if (j < 0 || j >= localSources.length) return;
    const next = [...localSources];
    [next[i], next[j]] = [next[j], next[i]];
    persist(next);
  };

  const clearCache = async () => {
    setClearing(true);
    try {
      const r = await api.clearArtworkCache();
      toast(`Cleared artwork cache (${r.cleared} cached file${r.cleared === 1 ? "" : "s"})`);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setClearing(false);
    }
  };

  return (
    <Section title="Artwork sources" id="artwork">
      <p className="muted small">
        Choose and order the providers used when searching for higher-resolution album artwork. YouTube thumbnails always
        remain available as a fallback.
      </p>
      <ol className="source-list">
        {localSources.map((s, i) => {
          const meta = ARTWORK_SOURCE_LABELS[s.id];
          const isYoutube = s.id === "youtube";
          return (
            <li key={s.id} className={`source-row ${s.on ? "" : "off"}`}>
              <span className="source-rank" aria-hidden>
                {i + 1}
              </span>
              <div className="source-text">
                <div className="source-name">{meta.title}</div>
                <div className="source-state">{meta.detail}</div>
              </div>
              <div className="source-move">
                <button
                  className="icon-btn"
                  disabled={i === 0 || isYoutube}
                  onClick={() => move(i, -1)}
                  aria-label={`Move ${meta.title} up`}
                  title="Move up"
                >
                  <ChevronUp size={20} />
                </button>
                <button
                  className="icon-btn"
                  disabled={i === localSources.length - 1 || isYoutube || localSources[i + 1]?.id === "youtube"}
                  onClick={() => move(i, 1)}
                  aria-label={`Move ${meta.title} down`}
                  title="Move down"
                >
                  <ChevronDown size={20} />
                </button>
              </div>
              <label className="switch">
                <input
                  type="checkbox"
                  checked={isYoutube ? true : s.on}
                  disabled={isYoutube}
                  aria-label={`Use ${meta.title}`}
                  onChange={(e) =>
                    persist(localSources.map((q) => (q.id === s.id ? { ...q, on: e.target.checked } : q)))
                  }
                />
              </label>
            </li>
          );
        })}
      </ol>
      <div className="row gap wrap">
        <button className="btn ghost small" disabled={clearing} onClick={clearCache}>
          {clearing ? "Clearing…" : "Clear artwork cache"}
        </button>
      </div>
    </Section>
  );
}

function ContentFiltersSection() {
  const toast = useStore((s) => s.toastMsg);
  const [filters, setFilters] = useState<ContentFilter[]>([]);
  const [loading, setLoading] = useState(true);

  const load = useCallback(() => {
    api
      .filters()
      .then((r) => setFilters(r.filters ?? []))
      .catch(() => {})
      .finally(() => setLoading(false));
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  const remove = async (f: ContentFilter) => {
    try {
      await api.removeFilter(f.kind, f.target);
      setFilters((cur) => cur.filter((x) => !(x.kind === f.kind && x.target === f.target)));
      toast(`Restored “${f.label || f.target}”`);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const clearAll = async () => {
    if (!confirm(`Clear all ${filters.length} content filters?`)) return;
    try {
      const r = await api.clearFilters();
      setFilters([]);
      toast(`Cleared ${r.deleted} filter${r.deleted === 1 ? "" : "s"}`);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const blocked = filters.filter((f) => f.kind === "block_artist");
  const disliked = filters.filter((f) => f.kind === "dislike");
  const hidden = filters.filter((f) => f.kind === "hide");

  const renderGroup = (title: string, items: ContentFilter[], actionLabel: string) => (
    <div className="filter-group">
      <div className="small muted" style={{ marginBottom: 4 }}>
        <strong>{title}</strong> ({items.length})
      </div>
      {items.length === 0 ? (
        <p className="small muted" style={{ margin: "2px 0 8px" }}>
          None
        </p>
      ) : (
        <ul className="filter-list">
          {items.map((f) => (
            <li key={`${f.kind}:${f.target}`} className="filter-row">
              <span className="ellipsis small">{f.label || f.target}</span>
              <button className="btn ghost small" onClick={() => remove(f)}>
                <CloseIcon size={13} /> {actionLabel}
              </button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );

  return (
    <Section title="Hidden & Blocked" state={filters.length ? "warn" : "off"} id="filters">
      <p className="muted small">
        Blocked artists, disliked songs, and hidden tracks are skipped automatically in radio, autoplay, and recommendations.
      </p>
      {loading ? (
        <div className="spinner" />
      ) : (
        <>
          {renderGroup("Blocked Artists", blocked, "Unblock")}
          {renderGroup("Disliked Songs", disliked, "Restore")}
          {renderGroup("Hidden Songs", hidden, "Unhide")}
          {filters.length > 0 && (
            <button className="btn ghost small danger" onClick={clearAll} style={{ marginTop: 8 }}>
              Clear all filters
            </button>
          )}
        </>
      )}
    </Section>
  );
}

function OfflineDownloadsSection() {
  const toast = useStore((s) => s.toastMsg);
  const offline = useOfflineDownloads();
  const [clearing, setClearing] = useState(false);

  return (
    <Section title="Offline & Downloads" state={offline.offlineMode ? "ok" : "off"} id="offline">
      <label className="switch block">
        <input
          type="checkbox"
          checked={offline.offlineMode}
          onChange={(e) => {
            setOfflineMode(e.target.checked);
            toast(e.target.checked ? "Offline mode enabled" : "Offline mode disabled");
          }}
        />
        <span>Offline Mode (play only locally downloaded tracks & local music folder)</span>
      </label>
      <p className="small muted">
        {isOfflineStorageSupported() ? (
          <>
            Downloaded on this device: <strong>{offline.downloadedCount}</strong> track
            {offline.downloadedCount === 1 ? "" : "s"} ({formatBytes(offline.totalBytes)}).
          </>
        ) : (
          "Offline audio downloads require HTTPS or localhost (Cache Storage is unavailable on this origin)."
        )}
      </p>
      {offline.downloadedCount > 0 && (
        <button
          className="btn ghost small danger"
          disabled={clearing}
          onClick={async () => {
            if (!confirm(`Remove all ${offline.downloadedCount} downloaded tracks from this device?`)) return;
            setClearing(true);
            try {
              await clearAllDownloads();
              toast("Cleared all offline downloads");
            } finally {
              setClearing(false);
            }
          }}
        >
          {clearing ? "Clearing…" : "Clear all downloads"}
        </button>
      )}
    </Section>
  );
}

function BackupRestoreSection({ reload }: { reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [exporting, setExporting] = useState(false);
  const [restoring, setRestoring] = useState(false);
  const [mode, setMode] = useState<"merge" | "replace">("merge");
  const [result, setResult] = useState<Record<string, number> | null>(null);

  const exportJson = async () => {
    setExporting(true);
    try {
      const data = await api.exportBackup();
      const blob = new Blob([JSON.stringify(data, null, 2)], { type: "application/json" });
      const a = document.createElement("a");
      a.href = URL.createObjectURL(blob);
      a.download = `ytp-backup-${new Date().toISOString().slice(0, 10)}.json`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 10_000);
      toast("Backup exported");
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setExporting(false);
    }
  };

  const handleRestore = async (file: File | undefined) => {
    if (!file) return;
    if (
      mode === "replace" &&
      !confirm("Replace mode overwrites existing playlists, library, pins, folders, and filters with the backup file. Continue?")
    ) {
      return;
    }
    setRestoring(true);
    setResult(null);
    try {
      const parsed = JSON.parse(await file.text()) as BackupData;
      const res = await api.restoreBackup(mode, parsed);
      setResult(res.counts ?? {});
      toast(`Backup restored (${res.mode})`);
      reload();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setRestoring(false);
    }
  };

  return (
    <Section title="Backup & Restore" id="backup">
      <p className="muted small">
        Export your playlists, library, folders, pins, content filters, followed artists, and preferences as JSON — or
        restore a previous backup.
      </p>
      <div className="row gap wrap" style={{ marginBottom: 12 }}>
        <button className="btn" disabled={exporting} onClick={exportJson}>
          {exporting ? "Exporting…" : "Export Backup (.json)"}
        </button>
      </div>
      <div className="subsection">
        <strong className="small">Restore from backup file</strong>
        <div className="row gap wrap">
          <select
            className="input"
            value={mode}
            onChange={(e) => setMode(e.target.value as "merge" | "replace")}
            aria-label="Restore mode"
          >
            <option value="merge">Merge (keep existing + add backup)</option>
            <option value="replace">Replace (overwrite existing data)</option>
          </select>
          <label className={`btn ghost ${restoring ? "disabled" : ""}`}>
            {restoring ? "Restoring…" : "Restore Backup…"}
            <input
              type="file"
              accept=".json,application/json"
              hidden
              disabled={restoring}
              onChange={(e) => {
                handleRestore(e.target.files?.[0]);
                e.target.value = "";
              }}
            />
          </label>
        </div>
        {result && (
          <div className="notice small" style={{ marginTop: 8 }}>
            <strong>Restored:</strong>{" "}
            {Object.entries(result)
              .map(([k, v]) => `${k}: ${v}`)
              .join(" · ")}
          </div>
        )}
      </div>
    </Section>
  );
}

function ExportFolder({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [editing, setEditing] = useState(false);
  const [dir, setDir] = useState("");
  const dirs = status.spotify.exportDirs ?? [];
  const save = async (value: string) => {
    try {
      await api.playlists.spotifyExportDir(value);
      setEditing(false);
      reload();
    } catch (e) {
      toast((e as Error).message);
    }
  };
  return (
    <div className="small" style={{ marginBottom: 10 }}>
      {dirs.length ? (
        <>
          Playlist exports (CSV) are picked up from <code>{dirs.join("; ")}</code>
          {status.spotify.exportDirSet ? " (set here)" : ""}.{" "}
        </>
      ) : (
        <>The server found no Downloads folder to watch, so drop export files on the playlist page instead. </>
      )}
      {!editing ? (
        <button
          className="link-btn"
          onClick={() => {
            setDir(dirs.join("; "));
            setEditing(true);
          }}
        >
          Change
        </button>
      ) : (
        <div className="row gap wrap" style={{ marginTop: 6 }}>
          <input
            className="input grow"
            placeholder="Folder on the server, e.g. /mnt/c/Users/you/Downloads"
            value={dir}
            onChange={(e) => setDir(e.target.value)}
          />
          <button className="btn small" onClick={() => save(dir)}>
            Save
          </button>
          {status.spotify.exportDirSet && (
            <button className="btn ghost small" onClick={() => save("")}>
              Use Downloads
            </button>
          )}
        </div>
      )}
    </div>
  );
}

function Spotify({ status, reload }: { status: Status; reload: () => void }) {
  return (
    <Section title="Spotify playlists" id="spotify">
      <p className="muted small">
        Spotify playlists imported on the Playlists page show their first 100 songs from Spotify's public page. For
        longer ones, “Sync now” on the playlist copies its link and opens Chosic's playlist exporter: paste the link there
        and download the CSV, and the server picks the download up by itself and fills in the rest.
      </p>
      <ExportFolder status={status} reload={reload} />
    </Section>
  );
}

function Deezer({ status, reload }: { status: Status; reload: () => void }) {
  const on = status.prefs.deezer;
  return (
    <Section title="Deezer" state={on ? "ok" : "off"}>
      <label className="switch block">
        <input
          type="checkbox"
          checked={on}
          onChange={(e) => api.setPrefs({ ...status.prefs, deezer: e.target.checked }).then(reload)}
        />
        <span>Show the Deezer favourites import in Library → Import</span>
      </label>
    </Section>
  );
}

function ListeningProfile() {
  const p = useProfile();
  const fresh = p.active === "fresh";
  return (
    <Section title="Fresh start" state={fresh ? "ok" : "off"}>
      <p className="small muted">
        Listen as a brand-new user with no history — handy for discovering music outside your usual taste, or for guests. While
        it's on, YouTube Music sees an anonymous new listener (not your Google account), the app keeps a separate play history
        and queue that its recommendations learn from, and nothing is scrobbled to Last.fm or added to your YouTube history.
        Your library, playlists and settings stay the same.
      </p>
      <ProfileToggle />
      {p.loaded && (p.freshPlays > 0 || fresh) && (
        <div className="row gap wrap">
          <span className="small muted">
            Fresh start history: {p.freshPlays} play{p.freshPlays === 1 ? "" : "s"}
            {p.freshStartedAt ? ` since ${new Date(p.freshStartedAt * 1000).toLocaleDateString()}` : ""}.
          </span>
          <button
            className="btn ghost small"
            onClick={() => confirm("Forget everything the Fresh start profile has learned and start over?") && resetFresh()}
          >
            Reset to brand new
          </button>
        </div>
      )}
    </Section>
  );
}

function Preferences({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const openAudioEffects = useStore((s) => s.openAudioEffects);
  const openSleepTimer = useStore((s) => s.openSleepTimer);
  const openConnect = useStore((s) => s.openConnect);
  const lyricsPrefs = useStore((s) => s.lyricsPrefs);
  const setLyricsPrefs = useStore((s) => s.setLyricsPrefs);

  const deviceName = useConnect((s) => s.deviceName);
  const setDeviceName = useConnect((s) => s.setDeviceName);
  const devicesCount = useConnect((s) => s.devices.length);
  const [nameDraft, setNameDraft] = useState(deviceName);
  useEffect(() => setNameDraft(deviceName), [deviceName]);

  const [p, setP] = useState<Prefs>(status.prefs);
  useEffect(() => setP(status.prefs), [status.prefs]);
  const update = async (patch: Partial<Prefs>) => {
    const np = { ...p, ...patch };
    setP(np);
    await api.setPrefs(np);
    reload();
  };

  return (
    <Section title="Playback" id="playback">
      {/* Quick-open Audio Effects, Sleep Timer & Connected Devices */}
      <div className="quick-actions-grid">
        <button className="quick-action-btn" onClick={openAudioEffects}>
          <strong>Audio Effects</strong>
          <span className="small muted">EQ, playback speed & loudness</span>
        </button>
        <button className="quick-action-btn" onClick={openSleepTimer}>
          <strong>Sleep Timer</strong>
          <span className="small muted">Pause after countdown or track</span>
        </button>
        <button className="quick-action-btn" onClick={openConnect}>
          <strong>Connected Devices</strong>
          <span className="small muted">
            {devicesCount > 0 ? `${devicesCount} active device${devicesCount === 1 ? "" : "s"}` : "Handoff & remote control"}
          </span>
        </button>
      </div>

      {/* Editable device name for Connect */}
      <form
        className="row gap wrap"
        style={{ margin: "10px 0 12px" }}
        onSubmit={(e) => {
          e.preventDefault();
          setDeviceName(nameDraft);
          toast(`Device name set to “${nameDraft.trim()}”`);
        }}
      >
        <label className="field grow">
          <span>This device's name (for Connected Devices)</span>
          <input
            className="input"
            value={nameDraft}
            onChange={(e) => setNameDraft(e.target.value)}
            placeholder="e.g. Living Room Browser"
          />
        </label>
        <button
          className="btn ghost small"
          type="submit"
          style={{ alignSelf: "flex-end" }}
          disabled={!nameDraft.trim() || nameDraft.trim() === deviceName}
        >
          Save name
        </button>
      </form>

      {/* Lyrics Preferences */}
      <div className="subsection">
        <strong className="small">Lyrics</strong>
        <label className="switch">
          <input
            type="checkbox"
            checked={lyricsPrefs.showButton}
            onChange={(e) => setLyricsPrefs({ showButton: e.target.checked })}
          />
          <span>Show lyrics button in Now Playing</span>
        </label>
        <label className="switch">
          <input
            type="checkbox"
            checked={lyricsPrefs.preferSynced}
            onChange={(e) => setLyricsPrefs({ preferSynced: e.target.checked })}
          />
          <span>Prefer time-synced lyrics when available</span>
        </label>
      </div>

      <label className="switch block">
        <input type="checkbox" checked={p.scrobble} onChange={(e) => update({ scrobble: e.target.checked })} />
        <span>Scrobble to Last.fm</span>
      </label>
      {youtubeOn(status) && (
        <label className="switch block">
          <input type="checkbox" checked={p.reportYoutube} onChange={(e) => update({ reportYoutube: e.target.checked })} />
          <span>Add played tracks to my YouTube watch history (improves YouTube Music recommendations)</span>
        </label>
      )}
      <label className="switch block">
        <input type="checkbox" checked={p.loveOnLastfm} onChange={(e) => update({ loveOnLastfm: e.target.checked })} />
        <span>♥ also loves / un-loves the song on Last.fm</span>
      </label>
      <label className="field">
        <span className="small">Daily Last.fm loves sync</span>
        <select
          className="input"
          value={p.lastfmSync}
          onChange={(e) => update({ lastfmSync: e.target.value as Prefs["lastfmSync"] })}
        >
          <option value="off">Off</option>
          <option value="pull">Loved tracks → library</option>
          <option value="both">Two-way: library ↔ loved tracks</option>
        </select>
      </label>
      <AudioCache status={status} hours={p.audioCacheHours} onChange={(h) => update({ audioCacheHours: h })} reload={reload} />
      <AudioQuality />
      <Crossfade />
    </Section>
  );
}

const CACHE_FOREVER = -1;

const CACHE_HOURS = [
  [0, "Off"],
  [1, "1 hour"],
  [3, "3 hours"],
  [6, "6 hours"],
  [12, "12 hours"],
  [24, "1 day"],
  [72, "3 days"],
  [168, "1 week"],
  [720, "30 days"],
  [CACHE_FOREVER, "Forever"],
] as const;

function AudioCache({
  status,
  hours,
  onChange,
  reload,
}: {
  status: Status;
  hours: number;
  onChange: (h: number) => void;
  reload: () => void;
}) {
  const toast = useStore((s) => s.toastMsg);
  const [clearing, setClearing] = useState(false);
  const c = status.audioCache;
  const options: [number, string][] = CACHE_HOURS.map(([h, l]) => [h, l]);
  if (!options.some(([h]) => h === hours)) options.push([hours, `${hours} hours`]);
  const size = c.bytes >= 1e9 ? `${(c.bytes / 1e9).toFixed(1)} GB` : `${Math.round(c.bytes / 1e6)} MB`;

  const clearServerCache = async () => {
    if (!confirm(`Delete all ${c.files} cached MP3 file${c.files === 1 ? "" : "s"} (${size}) from the server?`)) return;
    setClearing(true);
    try {
      const r = await api.clearAudioCache();
      toast(`Cleared server audio cache (${r.removed} file${r.removed === 1 ? "" : "s"} removed)`);
      reload();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setClearing(false);
    }
  };

  return (
    <div className="field" style={{ marginTop: 12 }}>
      <label className="field">
        <span className="small">Keep MP3 copies of YouTube plays</span>
        <select className="input" value={hours} disabled={!c.available} onChange={(e) => onChange(Number(e.target.value))}>
          {options.map(([h, l]) => (
            <option key={h} value={h}>
              {l}
            </option>
          ))}
        </select>
        <span className="small muted">
          {c.available
            ? `Once a song from YouTube has fully loaded at high quality, the server saves it as a tagged MP3 (title, artist, album, cover) and plays that copy instead, shown as “Cached”. ${c.files} saved now (${size}).` +
              (hours === CACHE_FOREVER
                ? " Copies are never deleted automatically."
                : "")
            : "Needs ffmpeg on the server (install it, or set YTP_FFMPEG), then restart the server."}
        </span>
      </label>
      {c.available && c.files > 0 && (
        <div className="row" style={{ marginTop: 6 }}>
          <button type="button" className="btn ghost small danger" disabled={clearing} onClick={clearServerCache}>
            {clearing ? "Clearing…" : "Clear server audio cache"}
          </button>
        </div>
      )}
    </div>
  );
}

function AudioQuality() {
  const [pref, setPref] = useState<QualityPref>(getQualityPref);
  const net = useStore((s) => s.netKbps);
  const budget = useStore((s) => s.qualityBudget);
  const speed = net == null ? null : net >= 1000 ? `${(net / 1000).toFixed(1)} Mbps` : `${net} kbps`;
  return (
    <label className="field" style={{ marginTop: 12 }}>
      <span className="small">
        Audio quality <span className="muted">· this device only</span>
      </span>
      <select
        className="input"
        value={pref}
        onChange={(e) => {
          const v = e.target.value as QualityPref;
          setPref(v);
          setQualityPref(v);
        }}
      >
        <option value="auto">Automatic · adjusts to the connection to your server</option>
        <option value="high">High · original quality (YouTube ~130 kbps, Plex file as-is)</option>
        <option value="normal">Normal · about 96 kbps (YouTube ~66 kbps)</option>
        <option value="low">Low · about 50–64 kbps, for very slow connections</option>
      </select>
      <span className="small muted">
        {speed ? `Measured connection to the server: about ${speed}. ` : "The connection to the server is measured as songs load. "}
        {pref === "auto" && (budget == null ? "Streaming at full quality." : `New songs are limited to about ${budget} kbps.`)}
        {pref === "auto" && " A stall mid-song switches it to lower quality straight away."}
      </span>
    </label>
  );
}

function Crossfade() {
  const [secs, setSecs] = useState(getCrossfade);
  if (!crossfadeSupported) {
    return (
      <p className="small muted">
        Crossfade isn't available in this browser (iPhone and iPad don't let web pages change the volume). The next song
        is still downloaded ahead of time.
      </p>
    );
  }
  return (
    <label className="field" style={{ marginTop: 12 }}>
      <span className="small">
        Crossfade between songs: <strong>{secs === 0 ? "off" : `${secs} s`}</strong>
        <span className="muted"> · this device only</span>
      </span>
      <input
        type="range"
        className="crossfade-range"
        min={0}
        max={CROSSFADE_MAX}
        step={1}
        value={secs}
        onChange={(e) => {
          const v = Number(e.target.value);
          setSecs(v);
          setCrossfade(v);
        }}
      />
      <span className="small muted">
        The next song in the queue is loaded once the current one has finished downloading, so songs change without a pause
        {secs > 0 ? `, and the last ${secs} s of each song fade into the next` : ""}.
      </span>
    </label>
  );
}

function ServerSection({ status, reload }: { status: Status; reload: () => void }) {
  const ts = status.tailscale;
  const joining = ts.mode !== "none" && !ts.online;
  useEffect(() => {
    if (!joining) return;
    const t = setInterval(reload, 3000);
    return () => clearInterval(t);
  }, [joining, reload]);

  const via = ts.mode === "embedded" ? "built-in Tailscale" : "this machine's Tailscale";
  return (
    <Section title="Server on Tailscale" state={ts.online ? "ok" : ts.mode === "none" ? "off" : "warn"}>
      {ts.online ? (
        <p className="small">
          Your server is on your tailnet as <code>{ts.dnsName ?? "?"}</code>
          {ts.ips[0] ? ` (${ts.ips[0]})` : ""}, via {via}. Your devices can reach it at <code>{ts.url ?? "—"}</code>.
        </p>
      ) : ts.mode === "none" ? (
        <p className="small">Your server isn't on your tailnet, so devices can't reach it away from home.</p>
      ) : (
        <p className="small">
          {ts.state === "NeedsLogin"
            ? "The server is waiting to be signed in to your tailnet."
            : ts.state === "NeedsMachineAuth"
              ? "The server is signed in and waiting for approval in the Tailscale admin console."
              : "The server is joining your tailnet…"}
        </p>
      )}
      {ts.authUrl && !ts.online && (
        <a className="btn" href={ts.authUrl} target="_blank" rel="noreferrer">
          Sign the server in to Tailscale
        </a>
      )}
      {ts.hint && <p className={`small ${ts.online ? "muted" : "warn-text"}`}>{ts.hint}</p>}
    </Section>
  );
}

function DeviceSection({ status }: { status: Status | null }) {
  const canvas = useRef<HTMLCanvasElement>(null);
  const conn = useConnection((s) => s.conn);
  const fallback = useConnection((s) => s.tailnet);
  const directAvailable = useConnection((s) => s.directAvailable);
  const pageWithoutServer = useConnection((s) => s.pageWithoutServer);
  const ready = useTransportReady();
  const tn = useTailnet();
  const toast = useStore((s) => s.toastMsg);
  const [enabling, setEnabling] = useState(false);
  const [checking, setChecking] = useState(false);
  const appUrl = location.origin;
  const serverOnTailnet = status?.tailscale.online;

  useEffect(() => {
    if (canvas.current) QRCode.toCanvas(canvas.current, appUrl, { width: 160, margin: 1 }).catch(() => {});
  }, [appUrl, ready]);

  const needsSetup = conn?.mode === "tailnet" ? tn.phase !== "running" : !ready && !fallback && directAvailable === false;
  const showSetup = enabling || needsSetup;
  const state = ready ? "ok" : conn ? "warn" : "off";

  return (
    <Section title="This device" state={state} id="connection">
      <p className="small">
        {conn?.mode === "direct" ? (
          <>
            Connected <strong>directly</strong> to your server at {location.host}.
          </>
        ) : conn?.mode === "tailnet" ? (
          <>
            Connected <strong>through Tailscale</strong> — {location.host} can't reach your server from here. Switches back to
            direct automatically when it can.
          </>
        ) : directAvailable === false && pageWithoutServer ? (
          <>
            This page loads from {location.host}, but the <strong>ytp server behind it isn't answering</strong> — it's
            probably not running.{" "}
            {location.port === "5173" && (
              <>
                You're on the Vite dev server, which forwards <code>/api</code> to the ytp server (default{" "}
                <code>127.0.0.1:8080</code>, or <code>YTP_BACKEND</code>); start it with <code>scripts/dev.sh</code> or{" "}
                <code>cargo run</code> in <code>server/</code>.
              </>
            )}
          </>
        ) : directAvailable === false ? (
          <>Your server isn't reachable at {location.host} from here.</>
        ) : (
          <>Checking…</>
        )}
      </p>
      {conn && <p className="small muted">Plays {playbackMode()}.</p>}

      <div className="subsection">
        <div className="row between">
          <strong>Away-from-home access</strong>
          <span className={`pill ${fallback ? "on" : ""}`}>{fallback ? "On" : "Off"}</span>
        </div>
        <p className="small muted">
          When this device can't reach {location.host} (e.g. you're out), it signs in to your tailnet by itself — no
          Tailscale app or VPN needed — and connects to your server that way.
        </p>
        {fallback && !showSetup && (
          <p className="small">
            Uses <code>{fallback.server}</code>
            {tn.self ? (
              <>
                {" "}
                as <code>{tn.self.name.replace(/\.$/, "")}</code>
              </>
            ) : null}
            .
          </p>
        )}

        {showSetup ? (
          <TailnetSetup
            onSaved={() => {
              setEnabling(false);
              toast(directAvailable ? "Away-from-home access is on" : "Connected through Tailscale");
            }}
          />
        ) : !fallback ? (
          <>
            {status && !serverOnTailnet && (
              <p className="small warn-text">Put your server on Tailscale first (see “Server on Tailscale” above).</p>
            )}
            <button className="btn" disabled={!!status && !serverOnTailnet} onClick={() => setEnabling(true)}>
              Turn on
            </button>
          </>
        ) : (
          <div className="row gap wrap">
            <button className="btn ghost small" onClick={() => setEnabling(true)}>
              Change
            </button>
            <button
              className="btn ghost small danger"
              onClick={() => {
                tailnetLogout();
                setTailnetConfig(null);
                location.reload();
              }}
            >
              Turn off
            </button>
          </div>
        )}
      </div>

      <div className="row gap wrap">
        <button
          className="btn ghost small"
          disabled={checking}
          onClick={async () => {
            setChecking(true);
            const c = await detectConnection(true);
            setChecking(false);
            toast(c?.mode === "direct" ? "Server reachable directly" : c ? "Using Tailscale" : "Server not reachable");
          }}
        >
          {checking ? "Checking…" : "Check connection"}
        </button>
      </div>

      <details className="small">
        <summary className="muted">Open on your phone</summary>
        <div className="row gap wrap center">
          <canvas ref={canvas} className="qr" />
          <p className="muted" style={{ maxWidth: 360 }}>
            Scan to open <a href={appUrl}>{appUrl}</a>, then “Add to Home Screen” and turn on away-from-home access there.
            {!window.isSecureContext && <span className="warn-text"> This page isn't HTTPS, so it can't be installed.</span>}
          </p>
        </div>
      </details>
    </Section>
  );
}

function System({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [busy, setBusy] = useState(false);
  if (!youtubeOn(status)) {
    return (
      <Section title="yt-dlp" state="off">
        <p className="muted small">Not used while YouTube is off in Audio sources.</p>
      </Section>
    );
  }
  return (
    <Section title="yt-dlp" state={status.ytdlp.version ? "ok" : "warn"}>
      <div className="small">
        Version {status.ytdlp.version ?? "not installed"} <span className="muted">· {status.ytdlp.path}</span>
      </div>
      <p className="muted small">YouTube changes often; if playback breaks, updating yt-dlp usually fixes it.</p>
      <button
        className="btn ghost"
        disabled={busy}
        onClick={async () => {
          setBusy(true);
          try {
            const r = await api.updateYtdlp();
            toast(`yt-dlp ${r.version ?? "updated"}`);
            reload();
          } catch (e) {
            toast((e as Error).message);
          } finally {
            setBusy(false);
          }
        }}
      >
        {busy ? "Updating…" : "Update yt-dlp"}
      </button>
    </Section>
  );
}

function WindowStat({ label, w }: { label: string; w: YtLogWindow }) {
  return (
    <div className="log-stat">
      <div className="muted small">{label}</div>
      <div className="log-stat-num">{w.requests}</div>
      <div className="small">
        {w.requests > 0 && <>avg {w.avgMs} ms · max {(w.maxMs / 1000).toFixed(1)} s</>}
        {w.cacheHits > 0 && <span className="muted"> · {w.cacheHits} cached</span>}
      </div>
      {(w.timeouts > 0 || w.rateLimited > 0 || w.errors > 0) && (
        <div className="small error">
          {[
            w.timeouts && `${w.timeouts} timed out`,
            w.rateLimited && `${w.rateLimited} rate-limited`,
            w.errors && `${w.errors} failed`,
          ]
            .filter(Boolean)
            .join(" · ")}
        </div>
      )}
    </div>
  );
}

function CountList({ title, rows }: { title: string; rows: [string, number][] }) {
  if (!rows.length) return null;
  return (
    <div className="log-counts">
      <div className="small muted">{title}</div>
      {rows.map(([k, n]) => (
        <div key={k} className="row between small">
          <span className="ellipsis">{k}</span>
          <strong>{n}</strong>
        </div>
      ))}
    </div>
  );
}

function YouTubeLog({ status, reload }: { status: Status; reload: () => void }) {
  const toast = useStore((s) => s.toastMsg);
  const [log, setLog] = useState<YtLog | null>(null);
  const on = status.prefs.logYoutube;
  const refresh = useRef(() => api.youtubeLog().then(setLog).catch(() => {})).current;

  useEffect(() => {
    refresh();
    if (!on) return;
    const t = setInterval(refresh, 5000);
    return () => clearInterval(t);
  }, [on, refresh]);

  const toggle = async (enabled: boolean) => {
    await api.setPrefs({ ...status.prefs, logYoutube: enabled });
    reload();
    refresh();
  };
  const download = async () => {
    try {
      const blob = await api.youtubeLogFile();
      const a = document.createElement("a");
      a.href = URL.createObjectURL(blob);
      a.download = `youtube-${new Date().toISOString().slice(0, 19).replace(/:/g, "")}.log`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 10_000);
    } catch (e) {
      toast((e as Error).message);
    }
  };
  const s = log?.stats;

  return (
    <Section title="YouTube request log" state={on ? "ok" : "off"}>
      <p className="muted small">
        Records every call the server makes to YouTube (API requests, play reports, yt-dlp, artwork), how long it took,
        and which screen or background job caused it. Use it to see whether something is calling YouTube too often.
      </p>
      <label className="switch block">
        <input type="checkbox" checked={on} onChange={(e) => toggle(e.target.checked)} />
        <span>Log YouTube requests</span>
      </label>
      {log?.path && <div className="small muted">File on the server: {log.path}</div>}
      {log && (
        <div className="small muted">
          {status.prefs.importPace === "original" ? (
            <>Imports run at the original speed: no spacing between requests and no retries.</>
          ) : (
            <>
              Imports and syncs space their requests ~{(log.backgroundGapMs / 1000).toFixed(1)} s apart
              {log.backgroundGapMs > 4000 * { normal: 1, slow: 2, very_slow: 4, original: 1 }[status.prefs.importPace]
                ? " (slowed down after YouTube refused requests)"
                : ""}
              .
            </>
          )}
        </div>
      )}

      {s && (on || log.recent.length > 0) && (
        <>
          <div className="log-stats">
            <WindowStat label="Last minute" w={s.lastMinute} />
            <WindowStat label="Last 10 min" w={s.last10Minutes} />
            <WindowStat label="Last hour" w={s.lastHour} />
            <div className="log-stat">
              <div className="muted small">Busiest minute</div>
              <div className="log-stat-num">{s.peakPerMinute}</div>
              <div className="small muted">requests</div>
            </div>
          </div>
          <div className="log-breakdown">
            <CountList title="By caller (last hour)" rows={s.byOrigin} />
            <CountList title="By request (last hour)" rows={s.byEndpoint} />
            <CountList title="Same request 3+ times (last hour)" rows={s.repeated} />
          </div>

          <details className="log-recent">
            <summary className="small">Recent requests ({log.recent.length})</summary>
            <div className="log-table">
              {log.recent.map((e, i) => (
                <div key={`${e.ts}-${i}`} className={`log-line ${["ok", "hit", "waited"].includes(e.outcome) ? "" : "bad"}`}>
                  <span className="muted">{new Date(e.ts).toLocaleTimeString()}</span>
                  <span>
                    {e.kind} <strong>{e.endpoint}</strong> {e.detail && <span className="muted">{e.detail}</span>}
                  </span>
                  <span>
                    {e.outcome}
                    {e.status ? ` ${e.status}` : ""} · {e.ms} ms{e.attempt > 1 ? ` · try ${e.attempt}` : ""}
                  </span>
                  <span className="muted">{e.origin}</span>
                  {e.error && <span className="error">{e.error}</span>}
                </div>
              ))}
            </div>
          </details>

          <div className="row gap">
            <button className="btn ghost" onClick={download}>
              Download log
            </button>
            <button className="btn ghost" onClick={() => api.clearYoutubeLog().then(refresh)}>
              Clear
            </button>
          </div>
        </>
      )}
    </Section>
  );
}

export default function Settings() {
  const ready = useTransportReady();
  const [status, setStatus] = useState<Status | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [params] = useSearchParams();
  const toast = useStore((s) => s.toastMsg);
  const reload = useRef(() =>
    fetchStatus()
      .then((s) => {
        setStatus(s);
        setError(null);
        rememberServerStatus(s);
      })
      .catch((e) => setError(e.message)),
  ).current;

  useEffect(() => {
    if (ready) reload();
  }, [ready, reload]);

  useEffect(() => {
    if (params.get("lastfm") === "connected") toast("Last.fm connected");
    if (params.get("lastfm") === "error") toast("Last.fm connection failed");
  }, [params, toast]);

  useEffect(() => {
    if (location.hash === "#connection") document.getElementById("connection")?.scrollIntoView({ block: "start" });
  }, []);
  const loaded = !!status;
  useEffect(() => {
    const id = location.hash.slice(1);
    if (loaded && id && id !== "connection") document.getElementById(id)?.scrollIntoView({ block: "start" });
  }, [loaded]);

  return (
    <div className="page">
      <h1>Settings</h1>
      {!ready && <DeviceSection status={null} />}
      {ready && !status && !error && <div className="spinner" />}
      {ready && error && <p className="error">{error}</p>}
      {ready && status && (
        <>
          <Preferences status={status} reload={reload} />
          <OfflineDownloadsSection />
          <AudioSources status={status} reload={reload} />
          <ArtworkSourcesSection status={status} reload={reload} />
          <ScrobblingHub status={status} reload={reload} />
          <ContentFiltersSection />
          <YouTubeMusic status={status} reload={reload} />
          <Plex status={status} reload={reload} />
          <Jellyfin status={status} reload={reload} />
          <MusicFolder />
          <Spotify status={status} reload={reload} />
          <Deezer status={status} reload={reload} />
          <ListeningProfile />
          <BackupRestoreSection reload={reload} />
          <ServerSection status={status} reload={reload} />
          <DeviceSection status={status} />
          <System status={status} reload={reload} />
          <YouTubeLog status={status} reload={reload} />
          <Version status={status} />
        </>
      )}
      {!ready && <p className="muted small">Account and playback settings appear here once you're connected to your server.</p>}
    </div>
  );
}
