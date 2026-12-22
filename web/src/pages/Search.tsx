import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useNavigate, useSearchParams } from "react-router-dom";
import {
  api,
  isNotConnected,
  type HomeItem,
  type SearchFilter,
  type SearchHistoryItem,
  type SearchResults,
  type SearchSuggestion,
  type Track,
} from "../lib/api";
import { linkPath, parseYouTubeLink } from "../lib/links";
import { enqueue, playRadio } from "../lib/player";
import { TrackList, Cover } from "../components/TrackRow";
import { CloseIcon, SearchIcon } from "../components/Icons";
import { Card, itemLink, ShelfView } from "../components/Shelf";
import { useYoutubeOn } from "../lib/serverStatus";
import { folderActive, localApi } from "../lib/localFolder";
import { normalize, primaryArtist } from "../lib/matching";

type Tab = "all" | SearchFilter;
const TABS: { id: Tab; label: string }[] = [
  { id: "all", label: "All" },
  { id: "songs", label: "Songs" },
  { id: "artists", label: "Artists" },
  { id: "albums", label: "Albums" },
];

type SpeechRecognitionEventLike = {
  results: {
    [index: number]: { [index: number]: { transcript: string } };
  };
};

type SpeechRecognitionLike = {
  lang: string;
  interimResults: boolean;
  maxAlternatives: number;
  start: () => void;
  stop: () => void;
  onresult: ((ev: SpeechRecognitionEventLike) => void) | null;
  onerror: (() => void) | null;
  onend: (() => void) | null;
};

type SpeechRecognitionCtor = new () => SpeechRecognitionLike;

function getSpeechRecognitionCtor(): SpeechRecognitionCtor | null {
  if (typeof window === "undefined") return null;
  const w = window as unknown as {
    SpeechRecognition?: SpeechRecognitionCtor;
    webkitSpeechRecognition?: SpeechRecognitionCtor;
  };
  return w.SpeechRecognition ?? w.webkitSpeechRecognition ?? null;
}

/** The best match, shown big: an artist, album or song. */
function TopResult({ item, label: heading }: { item: HomeItem; label?: string }) {
  const nav = useNavigate();
  const link = itemLink(item);
  const kind = { artist: "Artist", album: "Album", playlist: "Playlist", song: "Song", video: "Video" }[item.kind];
  const label = heading ?? `Top result · ${kind}`;
  return (
    <button
      className="top-result"
      onClick={() => (item.track ? playRadio(item.track) : link && nav(link))}
    >
      <Cover src={item.thumbnail} size={96} round={item.kind === "artist"} />
      <div className="top-result-text">
        <div className="small muted">{label}</div>
        <div className="top-result-title">{item.title}</div>
        {item.subtitle && <div className="small muted">{item.subtitle}</div>}
      </div>
    </button>
  );
}

function Grid({ items }: { items: HomeItem[] }) {
  return (
    <div className="card-grid">
      {items.map((it, i) => (
        <Card key={i} item={it} size={140} />
      ))}
    </div>
  );
}

/** Songs from the music folder on this device (when it's set up and on). */
function folderSongs(query: string): Promise<Track[]> {
  return folderActive() ? localApi.search(query).catch(() => []) : Promise.resolve([]);
}

/** The folder's songs first, without the server's copies of the same songs. */
function withFolder(r: SearchResults, local: Track[]): SearchResults {
  if (!local.length) return r;
  const key = (t: Track) => `${primaryArtist(t.artist)}|${normalize(t.title)}`;
  const seen = new Set(local.map(key));
  return { ...r, songs: [...local, ...r.songs.filter((t) => !seen.has(key(t)))] };
}

const NO_RESULTS: SearchResults = { top: null, songs: [], artists: [], albums: [], playlists: [], videos: [] };

export default function Search() {
  const nav = useNavigate();
  const [params, setParams] = useSearchParams();
  const [q, setQ] = useState(params.get("q") ?? "");
  const [pickedTab, setTab] = useState<Tab>((params.get("tab") as Tab) || "all");
  // With YouTube off, search covers the songs in your libraries only (no artists or albums).
  const youtube = useYoutubeOn();
  const tabs = youtube ? TABS : TABS.filter((t) => t.id === "all" || t.id === "songs");
  const tab: Tab = tabs.some((t) => t.id === pickedTab) ? pickedTab : "all";
  const [results, setResults] = useState<SearchResults | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const input = useRef<HTMLInputElement>(null);

  // Recent search history
  const [history, setHistory] = useState<SearchHistoryItem[]>([]);
  const lastRecordedRef = useRef<string>("");

  // Instant autocomplete suggestions
  const [focused, setFocused] = useState(false);
  const [suggestions, setSuggestions] = useState<SearchSuggestion[]>([]);
  const [activeIdx, setActiveIdx] = useState(-1);
  const immediateRef = useRef(false);

  // Voice search
  const speechCtor = useMemo(() => getSpeechRecognitionCtor(), []);
  const recognitionRef = useRef<SpeechRecognitionLike | null>(null);
  const [listening, setListening] = useState(false);

  // A YouTube link in the box: playlists, albums and channels open directly; a video is shown
  // as the one result (playing needs a tap, which iOS requires anyway).
  const link = useMemo(() => (youtube ? parseYouTubeLink(q) : null), [q, youtube]);
  const [linkTrack, setLinkTrack] = useState<Track | null>(null);

  const loadHistory = useCallback(() => {
    api
      .searchHistory()
      .then((res) => setHistory(res.items ?? []))
      .catch(() => {});
  }, []);

  useEffect(() => {
    if (!params.get("q")) input.current?.focus();
    loadHistory();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  useEffect(() => {
    if (!q.trim()) {
      loadHistory();
    }
  }, [q, loadHistory]);

  // Instant autocomplete suggestions (120ms debounce while focused and non-empty)
  useEffect(() => {
    const query = q.trim();
    if (!focused || query.length < 1 || link) {
      setSuggestions([]);
      setActiveIdx(-1);
      return;
    }
    let alive = true;
    const t = setTimeout(() => {
      api
        .searchSuggestions(query)
        .then((res) => {
          if (!alive) return;
          setSuggestions(res.suggestions ?? []);
          setActiveIdx(-1);
        })
        .catch(() => {
          if (alive) setSuggestions([]);
        });
    }, 120);
    return () => {
      alive = false;
      clearTimeout(t);
    };
  }, [q, focused, link]);

  // Cleanup voice recognition on unmount
  useEffect(() => {
    return () => {
      try {
        recognitionRef.current?.stop();
      } catch {
        /* ignore */
      }
    };
  }, []);

  useEffect(() => {
    setLinkTrack(null);
    if (!link) return;
    setResults(null);
    if (link.kind !== "video") {
      // A short wait, so a link being typed out isn't opened half-way. Not written to the URL,
      // so going back returns to the search page without re-opening it.
      const t = setTimeout(() => {
        setQ("");
        nav(linkPath(link));
      }, 400);
      return () => clearTimeout(t);
    }
    let alive = true;
    setLoading(true);
    setError(null);
    api
      .track(link.videoId)
      .then((t) => alive && setLinkTrack(t))
      .catch((e) => alive && !isNotConnected(e) && setError(`Couldn't load that video: ${e.message}`))
      .finally(() => alive && setLoading(false));
    return () => {
      alive = false;
    };
  }, [link, nav]);

  useEffect(() => {
    const query = q.trim();
    if (!query || link) {
      setResults(null);
      return;
    }
    const ctrl = new AbortController();
    const delay = immediateRef.current ? 0 : 350;
    immediateRef.current = false;
    // One request per (debounced) query and tab; the server caches each for hours.
    const t = setTimeout(() => {
      setLoading(true);
      setError(null);
      setParams(tab === "all" ? { q: query } : { q: query, tab }, { replace: true });
      if (lastRecordedRef.current.toLowerCase() !== query.toLowerCase()) {
        lastRecordedRef.current = query;
        api.addSearchHistory(query).catch(() => {});
      }
      const local = tab === "all" || tab === "songs" ? folderSongs(query) : Promise.resolve([]);
      api
        .searchAll(query, tab === "all" ? undefined : tab, ctrl.signal)
        .then(async (res) => !ctrl.signal.aborted && setResults(withFolder(res, await local)))
        .catch(async (e) => {
          if (e.name === "AbortError") return;
          // The server couldn't search (e.g. every source of its own is off): the folder may still have it.
          const songs = await local;
          if (songs.length) return setResults({ ...NO_RESULTS, songs });
          if (!isNotConnected(e)) setError(e.message);
        })
        .finally(() => setLoading(false));
    }, delay);
    return () => {
      clearTimeout(t);
      ctrl.abort();
    };
  }, [q, tab, setParams, link]);

  const runQueryNow = (text: string) => {
    const clean = text.trim();
    if (!clean) return;
    immediateRef.current = true;
    setSuggestions([]);
    setFocused(false);
    setQ(clean);
    input.current?.blur();
  };

  const handleRemoveHistoryItem = async (queryText: string) => {
    setHistory((prev) => prev.filter((item) => item.query !== queryText));
    try {
      await api.removeSearchHistory(queryText);
    } catch {
      loadHistory();
    }
  };

  const handleClearHistory = async () => {
    setHistory([]);
    try {
      await api.removeSearchHistory();
    } catch {
      loadHistory();
    }
  };

  const toggleVoiceSearch = () => {
    if (!speechCtor) return;
    if (listening) {
      try {
        recognitionRef.current?.stop();
      } catch {
        /* ignore */
      }
      setListening(false);
      return;
    }
    try {
      const rec = new speechCtor();
      rec.lang = navigator.language || "en-US";
      rec.interimResults = false;
      rec.maxAlternatives = 1;
      rec.onresult = (ev) => {
        const transcript = ev.results?.[0]?.[0]?.transcript?.trim();
        if (transcript) {
          runQueryNow(transcript);
        }
      };
      rec.onerror = () => setListening(false);
      rec.onend = () => setListening(false);
      recognitionRef.current = rec;
      setListening(true);
      rec.start();
    } catch {
      setListening(false);
    }
  };

  const r = results;
  const empty =
    r && !r.top && !r.songs.length && !r.artists.length && !r.albums.length && !r.playlists.length && !r.videos.length;
  const artists = r ? [...(r.top?.kind === "artist" && tab === "artists" ? [r.top] : []), ...r.artists] : [];
  const albums = r ? [...(r.top?.kind === "album" && tab === "albums" ? [r.top] : []), ...r.albums] : [];
  const showDropdown = focused && suggestions.length > 0 && q.trim().length >= 1 && !link;

  return (
    <div className="page">
      <div style={{ position: "relative" }}>
        <div className="search-box">
          <SearchIcon size={20} />
          <input
            ref={input}
            data-search-input="true"
            className="input"
            type="search"
            placeholder={youtube ? "Songs, artists, albums, or a YouTube link" : "Songs in your libraries"}
            value={q}
            onFocus={() => setFocused(true)}
            onBlur={() => setTimeout(() => setFocused(false), 120)}
            onChange={(e) => {
              setQ(e.target.value);
              setFocused(true);
            }}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                setFocused(false);
                setSuggestions([]);
                return;
              }
              if (showDropdown && e.key === "ArrowDown") {
                e.preventDefault();
                setActiveIdx((i) => (i + 1) % suggestions.length);
                return;
              }
              if (showDropdown && e.key === "ArrowUp") {
                e.preventDefault();
                setActiveIdx((i) => (i <= 0 ? suggestions.length - 1 : i - 1));
                return;
              }
              if (e.key === "Enter") {
                if (showDropdown && activeIdx >= 0 && suggestions[activeIdx]) {
                  e.preventDefault();
                  runQueryNow(suggestions[activeIdx].text);
                  return;
                }
                if (linkTrack) {
                  playRadio(linkTrack);
                  return;
                }
                if (q.trim()) {
                  setFocused(false);
                  setSuggestions([]);
                }
              }
            }}
          />
          {speechCtor && (
            <button
              type="button"
              className="icon-btn"
              onClick={toggleVoiceSearch}
              aria-label={listening ? "Stop voice search" : "Voice search"}
              title={listening ? "Listening… click to stop" : "Voice search"}
              style={{
                width: 34,
                height: 34,
                color: listening ? "var(--accent)" : "var(--muted)",
                background: listening ? "color-mix(in srgb, var(--accent) 18%, transparent)" : undefined,
              }}
            >
              <svg
                width={18}
                height={18}
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                strokeWidth={2}
                strokeLinecap="round"
                strokeLinejoin="round"
                aria-hidden
              >
                <path d="M12 2a3 3 0 0 0-3 3v7a3 3 0 0 0 6 0V5a3 3 0 0 0-3-3z" />
                <path d="M19 10v2a7 7 0 0 1-14 0v-2" />
                <path d="M12 19v3M8 22h8" />
              </svg>
            </button>
          )}
        </div>

        {/* Autocomplete Suggestions Dropdown */}
        {showDropdown && (
          <div
            role="listbox"
            style={{
              position: "absolute",
              left: 0,
              right: 0,
              top: "calc(100% - 8px)",
              zIndex: 30,
              background: "var(--surface, var(--bg-2))",
              border: "1px solid var(--border, var(--line))",
              borderRadius: 14,
              padding: 6,
              boxShadow: "0 12px 32px rgba(0, 0, 0, 0.45)",
            }}
          >
            {suggestions.map((s, idx) => (
              <button
                key={`${s.kind}-${s.text}-${idx}`}
                type="button"
                role="option"
                aria-selected={idx === activeIdx}
                onMouseDown={(e) => e.preventDefault()}
                onClick={() => runQueryNow(s.text)}
                style={{
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "space-between",
                  gap: 10,
                  width: "100%",
                  padding: "9px 12px",
                  borderRadius: 10,
                  textAlign: "left",
                  background: idx === activeIdx ? "var(--surface-2, var(--bg-3))" : "transparent",
                }}
              >
                <span className="ellipsis" style={{ fontSize: 14 }}>
                  {s.text}
                </span>
                <span
                  className="pill"
                  style={{
                    fontSize: 11,
                    textTransform: "capitalize",
                    flexShrink: 0,
                    background:
                      s.kind === "history"
                        ? "var(--surface-2, var(--bg-3))"
                        : s.kind === "artist"
                          ? "color-mix(in srgb, var(--accent) 18%, var(--surface-2, var(--bg-3)))"
                          : "color-mix(in srgb, var(--accent-2, #7c3aed) 18%, var(--surface-2, var(--bg-3)))",
                  }}
                >
                  {s.kind}
                </span>
              </button>
            ))}
          </div>
        )}
      </div>

      {link?.kind === "video" && (
        <>
          {linkTrack && (
            <TopResult
              item={{
                kind: "song",
                title: linkTrack.title,
                subtitle: linkTrack.artist,
                thumbnail: linkTrack.thumbnail,
                videoId: linkTrack.videoId,
                track: linkTrack,
              }}
              label="From the link"
            />
          )}
          {link.list && (
            <button className="btn ghost" onClick={() => nav(linkPath({ kind: "playlist", id: link.list! }))}>
              Open the playlist this link is from
            </button>
          )}
        </>
      )}
      {q.trim() && !link && (
        <div className="tabs search-tabs" role="tablist">
          {tabs.map((t) => (
            <button
              key={t.id}
              role="tab"
              aria-selected={tab === t.id}
              className={tab === t.id ? "on" : ""}
              onClick={() => setTab(t.id)}
            >
              {t.label}
            </button>
          ))}
        </div>
      )}
      {loading && <div className="spinner" />}
      {error && <p className="error">{error}</p>}
      {r && !youtube && (
        <p className="notice small">YouTube is off (Settings → Audio sources), so these are songs from your libraries.</p>
      )}
      {r?.fallback && youtube && (
        <p className="notice small" title={r.fallback}>
          YouTube search isn&apos;t working right now, so these are songs from your libraries and the server&apos;s audio cache.
        </p>
      )}

      {r && tab === "all" && (
        <>
          {r.top && <TopResult item={r.top} />}
          {r.songs.length > 0 && (
            <section className="shelf">
              <div className="shelf-head">
                <h2>Songs</h2>
                <button className="btn small ghost" onClick={() => setTab("songs")}>
                  See all
                </button>
              </div>
              <TrackList tracks={r.songs.slice(0, 5)} onPlay={(i) => playRadio(r.songs[i])} />
            </section>
          )}
          {r.artists.length > 0 && <ShelfView shelf={{ title: "Artists", items: r.artists }} />}
          {r.albums.length > 0 && <ShelfView shelf={{ title: "Albums", items: r.albums }} />}
          {r.videos.length > 0 && (
            <ShelfView
              shelf={{
                title: "Videos",
                items: r.videos.map((t) => ({ kind: "video", title: t.title, subtitle: t.artist, thumbnail: t.thumbnail, videoId: t.videoId, track: t })),
              }}
            />
          )}
          {r.playlists.length > 0 && <ShelfView shelf={{ title: "Playlists", items: r.playlists }} />}
        </>
      )}

      {r && tab === "songs" && r.songs.length > 0 && (
        <>
          <div className="row gap">
            <button className="btn small ghost" onClick={() => enqueue(r.songs, "end")}>
              Add all to queue
            </button>
          </div>
          <TrackList tracks={r.songs} onPlay={(i) => playRadio(r.songs[i])} />
        </>
      )}
      {r && tab === "artists" && <Grid items={artists} />}
      {r && tab === "albums" && <Grid items={albums} />}

      {!loading && empty && !error && (
        <p className="muted">
          {!youtube
            ? "Nothing matching in your libraries."
            : r?.fallback
              ? "Nothing matching in your libraries or the audio cache."
              : "No results."}
        </p>
      )}

      {/* Recent Search History when query is empty */}
      {!q.trim() && (
        <>
          {history.length > 0 && (
            <section className="panel" style={{ marginTop: 8 }}>
              <div className="row between" style={{ marginBottom: 10 }}>
                <h2 style={{ margin: 0, fontSize: 16 }}>Recent searches</h2>
                <button type="button" className="btn small ghost" onClick={handleClearHistory}>
                  Clear history
                </button>
              </div>
              <div style={{ display: "flex", flexWrap: "wrap", gap: 8 }}>
                {history.map((item) => (
                  <div
                    key={`${item.query}-${item.searchedAt}`}
                    style={{
                      display: "inline-flex",
                      alignItems: "center",
                      gap: 4,
                      background: "var(--surface-2, var(--bg-3))",
                      border: "1px solid var(--border, var(--line))",
                      borderRadius: 999,
                      padding: "4px 6px 4px 12px",
                    }}
                  >
                    <button
                      type="button"
                      onClick={() => runQueryNow(item.query)}
                      style={{ fontSize: 13, fontWeight: 500, color: "var(--text)" }}
                    >
                      {item.query}
                    </button>
                    <button
                      type="button"
                      aria-label={`Remove ${item.query} from search history`}
                      onClick={() => void handleRemoveHistoryItem(item.query)}
                      style={{
                        display: "inline-grid",
                        placeItems: "center",
                        width: 22,
                        height: 22,
                        borderRadius: "50%",
                        color: "var(--muted)",
                      }}
                    >
                      <CloseIcon size={13} />
                    </button>
                  </div>
                ))}
              </div>
            </section>
          )}
          <p className="muted">
            {youtube ? "Find songs, artists and albums." : "Find songs in your libraries."} Tapping a song plays it with an
            automatic radio; use ⋯ to queue it instead.
          </p>
        </>
      )}
    </div>
  );
}
