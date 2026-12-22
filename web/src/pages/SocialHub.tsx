import { useCallback, useEffect, useRef, useState } from "react";
import { useSearchParams } from "react-router-dom";
import { api, fmtTime, isNotConnected, type CollabPlaylist, type ListeningRoom, type Track } from "../lib/api";
import { enqueue, playTracks, seek } from "../lib/player";
import { shareItem } from "../lib/share";
import { currentTrack, useStore } from "../lib/store";
import { Cover, TrackRow } from "../components/TrackRow";
import { BackIcon, PlayIcon, PlusIcon, QueueIcon, ShuffleIcon, TrashIcon } from "../components/Icons";

const SOCIAL_NAME_KEY = "ytp.social.name";

function readSocialName(): string {
  try {
    return localStorage.getItem(SOCIAL_NAME_KEY)?.trim() || "Listener";
  } catch {
    return "Listener";
  }
}

function shuffled<T>(a: T[]): T[] {
  const b = [...a];
  for (let i = b.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [b[i], b[j]] = [b[j], b[i]];
  }
  return b;
}

function parseRoomPayload(raw: string): ListeningRoom | null {
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== "object") return null;
    const obj = parsed as Record<string, unknown>;
    if (obj.room && typeof obj.room === "object") return obj.room as ListeningRoom;
    if (typeof obj.code === "string" && typeof obj.name === "string") return obj as unknown as ListeningRoom;
    return null;
  } catch {
    return null;
  }
}

export default function SocialHub() {
  const [params, setParams] = useSearchParams();
  const toast = useStore((s) => s.toastMsg);
  const curTrack = useStore(currentTrack);
  const queue = useStore((s) => s.queue);
  const playing = useStore((s) => s.playing);
  const position = useStore((s) => s.position);

  const [displayName, setDisplayName] = useState(readSocialName);
  const [tab, setTab] = useState<"jam" | "collab">(params.get("collab") ? "collab" : "jam");

  // Jam rooms state
  const [rooms, setRooms] = useState<ListeningRoom[]>([]);
  const [roomsLoading, setRoomsLoading] = useState(false);
  const [roomNameInput, setRoomNameInput] = useState("");
  const [roomCodeInput, setRoomCodeInput] = useState("");
  const [activeRoom, setActiveRoom] = useState<ListeningRoom | null>(null);
  const [sseLive, setSseLive] = useState(false);
  const [roomBusy, setRoomBusy] = useState(false);

  // Collaborative playlists & blends state
  const [playlists, setPlaylists] = useState<CollabPlaylist[]>([]);
  const [playlistsLoading, setPlaylistsLoading] = useState(false);
  const [collabName, setCollabName] = useState("");
  const [collabDesc, setCollabDesc] = useState("");
  const [collabCodeInput, setCollabCodeInput] = useState("");
  const [activeCollab, setActiveCollab] = useState<CollabPlaylist | null>(null);
  const [collabBusy, setCollabBusy] = useState(false);

  // Shared Blend state
  const [blendFriend, setBlendFriend] = useState("");
  const [blendTitle, setBlendTitle] = useState("");
  const [blendBusy, setBlendBusy] = useState(false);

  const saveDisplayName = (val: string) => {
    setDisplayName(val);
    try {
      localStorage.setItem(SOCIAL_NAME_KEY, val);
    } catch {
      /* ignore storage errors */
    }
  };

  const effectiveName = displayName.trim() || "Listener";

  const loadRooms = useCallback(async () => {
    setRoomsLoading(true);
    try {
      setRooms(await api.socialRooms());
    } catch (e) {
      if (!isNotConnected(e)) toast((e as Error).message);
    } finally {
      setRoomsLoading(false);
    }
  }, [toast]);

  const loadPlaylists = useCallback(async () => {
    setPlaylistsLoading(true);
    try {
      setPlaylists(await api.socialPlaylists());
    } catch (e) {
      if (!isNotConnected(e)) toast((e as Error).message);
    } finally {
      setPlaylistsLoading(false);
    }
  }, [toast]);

  useEffect(() => {
    if (tab === "jam") void loadRooms();
    else void loadPlaylists();
  }, [tab, loadRooms, loadPlaylists]);

  // Handle deep-link query params (?room=CODE or ?collab=CODE)
  const deepLinked = useRef(false);
  useEffect(() => {
    if (deepLinked.current) return;
    const rCode = params.get("room");
    const cCode = params.get("collab");
    if (rCode) {
      deepLinked.current = true;
      setTab("jam");
      api
        .joinSocialRoom(rCode.trim().toUpperCase(), effectiveName)
        .then((r) => {
          setActiveRoom(r);
          setParams({}, { replace: true });
        })
        .catch((e) => toast((e as Error).message));
    } else if (cCode) {
      deepLinked.current = true;
      setTab("collab");
      api
        .getSocialPlaylist(cCode.trim().toUpperCase())
        .then((p) => {
          setActiveCollab(p);
          setParams({}, { replace: true });
        })
        .catch((e) => toast((e as Error).message));
    }
  }, [params, effectiveName, setParams, toast]);

  // Live SSE stream for active Jam room
  const activeCode = activeRoom?.code ?? null;
  useEffect(() => {
    if (!activeCode || typeof EventSource === "undefined") {
      setSseLive(false);
      return;
    }
    const url = api.socialRoomEventsUrl(activeCode);
    const es = new EventSource(url);
    es.onopen = () => setSseLive(true);
    es.onmessage = (ev) => {
      const updated = parseRoomPayload(ev.data);
      if (updated) setActiveRoom(updated);
    };
    es.onerror = () => {
      setSseLive(false);
    };
    return () => {
      es.close();
      setSseLive(false);
    };
  }, [activeCode]);

  // Host state sync every 5s
  const isHost =
    !!activeRoom && activeRoom.hostName.trim().toLowerCase() === effectiveName.toLowerCase();
  useEffect(() => {
    if (!activeCode || !isHost) return;
    const push = () => {
      const s = useStore.getState();
      const track = currentTrack(s);
      const qTracks = s.queue ? s.queue.items.map((it) => it.track) : [];
      api
        .syncSocialRoom(activeCode, {
          track,
          position: s.position,
          isPlaying: s.playing,
          queue: qTracks.slice(0, 50),
        })
        .then(setActiveRoom)
        .catch(() => {});
    };
    const timer = setInterval(push, 5000);
    return () => clearInterval(timer);
  }, [activeCode, isHost]);

  const handleCreateRoom = async (e: React.FormEvent) => {
    e.preventDefault();
    setRoomBusy(true);
    try {
      const qTracks = queue ? queue.items.map((it) => it.track) : [];
      const room = await api.createSocialRoom({
        name: roomNameInput.trim() || `${effectiveName}'s Jam`,
        hostName: effectiveName,
        track: curTrack,
        position,
        isPlaying: playing,
        queue: qTracks.slice(0, 50),
      });
      setRoomNameInput("");
      setActiveRoom(room);
      toast(`Created room ${room.code}`);
    } catch (err) {
      toast((err as Error).message);
    } finally {
      setRoomBusy(false);
    }
  };

  const handleJoinRoom = async (code: string) => {
    const clean = code.trim().toUpperCase();
    if (!clean) return;
    setRoomBusy(true);
    try {
      const room = await api.joinSocialRoom(clean, effectiveName);
      setRoomCodeInput("");
      setActiveRoom(room);
      toast(`Joined ${room.name}`);
    } catch (err) {
      toast((err as Error).message);
    } finally {
      setRoomBusy(false);
    }
  };

  const handleAddCurrentToRoom = async () => {
    if (!activeRoom || !curTrack) {
      toast("Play a song first to add it to the room");
      return;
    }
    try {
      const updated = await api.syncSocialRoom(activeRoom.code, {
        addTrack: curTrack,
        addedBy: effectiveName,
      });
      setActiveRoom(updated);
      toast(`Added “${curTrack.title}” to ${activeRoom.name}`);
    } catch (err) {
      toast((err as Error).message);
    }
  };

  const handlePlayRoomTrack = () => {
    if (!activeRoom) return;
    const list: Track[] = [];
    if (activeRoom.track) list.push(activeRoom.track);
    for (const t of activeRoom.queue) {
      if (!list.some((x) => x.videoId === t.videoId)) list.push(t);
    }
    if (!list.length) {
      toast("No track in this room yet");
      return;
    }
    playTracks(list, 0);
    if (activeRoom.position > 2) {
      setTimeout(() => seek(activeRoom.position), 800);
    }
    toast(`Playing ${activeRoom.track?.title ?? list[0].title}`);
  };

  const handleShareCode = async (kind: "room" | "collab", code: string, title: string) => {
    const origin = typeof location !== "undefined" ? location.origin : "";
    const url = `${origin}/social?${kind}=${encodeURIComponent(code)}`;
    const res = await shareItem({
      title,
      text: `${kind === "room" ? "Join my YTP Jam room" : "Join my collaborative playlist"} "${title}" — code: ${code}`,
      url,
    });
    if (res === "copied") toast(`Copied code ${code} & invite link`);
    else if (res === "shared") toast("Invite shared");
  };

  const handleCreateCollab = async (e: React.FormEvent) => {
    e.preventDefault();
    const name = collabName.trim();
    if (!name) return;
    setCollabBusy(true);
    try {
      const pl = await api.createSocialPlaylist({
        name,
        description: collabDesc.trim() || undefined,
        createdBy: effectiveName,
        tracks: curTrack ? [curTrack] : [],
      });
      setCollabName("");
      setCollabDesc("");
      setActiveCollab(pl);
      void loadPlaylists();
      toast(`Created collaborative playlist (${pl.code})`);
    } catch (err) {
      toast((err as Error).message);
    } finally {
      setCollabBusy(false);
    }
  };

  const handleJoinCollab = async (code: string) => {
    const clean = code.trim().toUpperCase();
    if (!clean) return;
    setCollabBusy(true);
    try {
      const pl = await api.getSocialPlaylist(clean);
      setCollabCodeInput("");
      setActiveCollab(pl);
    } catch (err) {
      toast((err as Error).message);
    } finally {
      setCollabBusy(false);
    }
  };

  const handleAddCurrentToCollab = async () => {
    if (!activeCollab || !curTrack) {
      toast("Play a song first to add it");
      return;
    }
    try {
      const updated = await api.addSocialPlaylistTrack(activeCollab.code, curTrack, effectiveName);
      setActiveCollab(updated);
      toast(`Added “${curTrack.title}”`);
    } catch (err) {
      toast((err as Error).message);
    }
  };

  const handleRemoveCollabTrack = async (trackId: string) => {
    if (!activeCollab) return;
    try {
      const updated = await api.removeSocialPlaylistTrack(activeCollab.code, trackId);
      setActiveCollab(updated);
    } catch (err) {
      toast((err as Error).message);
    }
  };

  const handleCreateBlend = async (e: React.FormEvent) => {
    e.preventDefault();
    const friend = blendFriend.trim() || "Friend";
    setBlendBusy(true);
    try {
      const [hist, liked] = await Promise.all([
        api.history(undefined, 30).catch(() => []),
        api.library.liked().catch(() => []),
      ]);

      const queueTracks = (queue?.items ?? []).map((it) => it.track);
      const historyTracks = hist.map((h) => h.track);
      const likedTracks = liked.map((l) => l.track).filter((t): t is Track => Boolean(t));

      // Pool 1 (you): queue + half of recent history; Pool 2 (friend/discovery): liked + remaining history
      const dedupe = (list: Track[]) => {
        const seen = new Set<string>();
        return list.filter((t) => t.videoId && !seen.has(t.videoId) && Boolean(seen.add(t.videoId)));
      };

      const mine = dedupe([...queueTracks, ...historyTracks.filter((_, i) => i % 2 === 0)]).slice(0, 20);
      const theirs = dedupe([...likedTracks, ...historyTracks.filter((_, i) => i % 2 === 1)]).slice(0, 20);

      if (mine.length === 0 && theirs.length === 0) {
        toast("Play or like a few songs first to generate a Shared Blend");
        return;
      }

      const blendedName = blendTitle.trim() || `${effectiveName} + ${friend} Blend`;
      const pl = await api.createSocialBlend({
        name: blendedName,
        contributors: [
          { name: effectiveName, tracks: mine.length ? mine : theirs.slice(0, 10) },
          { name: friend, tracks: theirs.length ? theirs : mine.slice(0, 10) },
        ],
      });
      setBlendFriend("");
      setBlendTitle("");
      setActiveCollab(pl);
      void loadPlaylists();
      toast(`Created Shared Blend (${pl.code})`);
    } catch (err) {
      toast((err as Error).message);
    } finally {
      setBlendBusy(false);
    }
  };

  return (
    <div className="page">
      <div className="row between wrap" style={{ marginBottom: 12, gap: 12 }}>
        <div>
          <h1 style={{ margin: "4px 0 2px" }}>Jam &amp; Collab</h1>
          <p className="muted small" style={{ margin: 0 }}>
            Listen together in live rooms, build collaborative playlists, and generate shared blends.
          </p>
        </div>
        <label className="row gap" style={{ fontSize: 13, color: "var(--muted)" }}>
          <span>Your name</span>
          <input
            className="input"
            value={displayName}
            onChange={(e) => saveDisplayName(e.target.value)}
            placeholder="Listener"
            style={{ width: 150, padding: "7px 10px" }}
          />
        </label>
      </div>

      <div className="tabs" role="tablist" style={{ marginBottom: 16 }}>
        <button
          role="tab"
          aria-selected={tab === "jam"}
          className={tab === "jam" ? "on" : ""}
          onClick={() => setTab("jam")}
        >
          Listening Rooms (Jam)
        </button>
        <button
          role="tab"
          aria-selected={tab === "collab"}
          className={tab === "collab" ? "on" : ""}
          onClick={() => setTab("collab")}
        >
          Collaborative Playlists &amp; Blends
        </button>
      </div>

      {/* ================= JAM ROOMS TAB ================= */}
      {tab === "jam" && (
        <>
          {activeRoom ? (
            <section>
              <div className="row between wrap" style={{ marginBottom: 12 }}>
                <button
                  className="btn small ghost"
                  onClick={() => {
                    setActiveRoom(null);
                    void loadRooms();
                  }}
                >
                  <BackIcon size={16} /> Leave room
                </button>
                <div className="row gap">
                  <span className={`pill ${sseLive ? "on" : ""}`}>
                    {sseLive ? "Live sync" : "Connecting…"}
                  </span>
                  <button
                    className="btn small ghost"
                    onClick={() => handleShareCode("room", activeRoom.code, activeRoom.name)}
                  >
                    Copy / Share code
                  </button>
                </div>
              </div>

              <div className="panel">
                <div className="row between wrap" style={{ marginBottom: 12 }}>
                  <div>
                    <h2 style={{ margin: 0 }}>{activeRoom.name}</h2>
                    <div className="muted small">
                      Hosted by <strong>{activeRoom.hostName}</strong>
                      {isHost ? " (you · auto-syncing every 5s)" : ""}
                    </div>
                  </div>
                  <div
                    style={{
                      fontFamily: "ui-monospace, monospace",
                      fontSize: 20,
                      fontWeight: 800,
                      letterSpacing: "0.14em",
                      padding: "6px 14px",
                      borderRadius: 10,
                      background: "var(--surface-2, var(--bg-3))",
                      border: "1px solid var(--border, var(--line))",
                    }}
                  >
                    {activeRoom.code}
                  </div>
                </div>

                {/* Participant chips */}
                <div className="row gap wrap" style={{ marginBottom: 16 }}>
                  {activeRoom.participants.map((p) => {
                    const hostChip = p.toLowerCase() === activeRoom.hostName.toLowerCase();
                    return (
                      <span
                        key={p}
                        className="pill"
                        style={
                          hostChip
                            ? {
                                background: "color-mix(in srgb, var(--accent) 22%, var(--surface-2, var(--bg-3)))",
                                color: "var(--text)",
                              }
                            : undefined
                        }
                      >
                        {hostChip ? `★ ${p} (Host)` : p}
                      </span>
                    );
                  })}
                </div>

                {/* Room Now Playing */}
                <div
                  style={{
                    background: "var(--surface-2, var(--bg-3))",
                    borderRadius: 12,
                    padding: 12,
                    marginBottom: 14,
                  }}
                >
                  <div className="muted small" style={{ marginBottom: 8 }}>
                    {activeRoom.isPlaying ? "Now playing in room" : "Paused in room"} ·{" "}
                    {fmtTime(activeRoom.position)}
                  </div>
                  {activeRoom.track ? (
                    <div className="row gap">
                      <Cover src={activeRoom.track.thumbnail} size={56} videoId={activeRoom.track.videoId} />
                      <div className="track-text">
                        <div className="track-title" style={{ fontWeight: 600 }}>
                          {activeRoom.track.title}
                        </div>
                        <div className="track-sub">{activeRoom.track.artist}</div>
                      </div>
                    </div>
                  ) : (
                    <p className="muted small" style={{ margin: 0 }}>
                      No track playing yet.
                    </p>
                  )}
                </div>

                <div className="row gap wrap">
                  <button className="btn small" onClick={handlePlayRoomTrack}>
                    <PlayIcon size={14} /> Play room track
                  </button>
                  <button
                    className="btn small ghost"
                    disabled={!curTrack}
                    onClick={handleAddCurrentToRoom}
                    title={curTrack ? `Add "${curTrack.title}" to room queue` : "Start playing a song first"}
                  >
                    <PlusIcon size={14} /> Add current song
                  </button>
                </div>
              </div>

              <div className="panel">
                <h2 style={{ marginBottom: 8 }}>Shared Room Queue ({activeRoom.queue.length})</h2>
                {activeRoom.queue.length === 0 ? (
                  <p className="muted small" style={{ margin: 0 }}>
                    Queue is empty. Tap <strong>Add current song</strong> to add tracks.
                  </p>
                ) : (
                  <div className="track-list">
                    {activeRoom.queue.map((t, i) => (
                      <TrackRow
                        key={`${t.videoId}-${i}`}
                        track={t}
                        onPlay={() => playTracks(activeRoom.queue, i)}
                      />
                    ))}
                  </div>
                )}
              </div>
            </section>
          ) : (
            <>
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns: "repeat(auto-fit, minmax(280px, 1fr))",
                  gap: 14,
                  marginBottom: 16,
                }}
              >
                <form className="panel" onSubmit={handleCreateRoom} style={{ marginBottom: 0 }}>
                  <h2>Start a Jam Room</h2>
                  <p className="muted small" style={{ marginTop: 0 }}>
                    Seeds with your current track &amp; queue so friends can listen along.
                  </p>
                  <div className="row gap">
                    <input
                      className="input grow"
                      placeholder="Room name (optional)"
                      value={roomNameInput}
                      onChange={(e) => setRoomNameInput(e.target.value)}
                    />
                    <button className="btn small" type="submit" disabled={roomBusy}>
                      Create
                    </button>
                  </div>
                </form>

                <form
                  className="panel"
                  onSubmit={(e) => {
                    e.preventDefault();
                    void handleJoinRoom(roomCodeInput);
                  }}
                  style={{ marginBottom: 0 }}
                >
                  <h2>Join by Code</h2>
                  <p className="muted small" style={{ marginTop: 0 }}>
                    Enter a 6-character Jam code from a friend.
                  </p>
                  <div className="row gap">
                    <input
                      className="input grow"
                      placeholder="6-char code (e.g. X7K9PQ)"
                      maxLength={8}
                      value={roomCodeInput}
                      onChange={(e) => setRoomCodeInput(e.target.value.toUpperCase())}
                      style={{ fontFamily: "ui-monospace, monospace", letterSpacing: "0.08em" }}
                    />
                    <button
                      className="btn small"
                      type="submit"
                      disabled={roomBusy || roomCodeInput.trim().length < 4}
                    >
                      Join
                    </button>
                  </div>
                </form>
              </div>

              <section className="panel">
                <div className="row between" style={{ marginBottom: 10 }}>
                  <h2 style={{ margin: 0 }}>Active Rooms</h2>
                  <button className="btn small ghost" onClick={() => void loadRooms()}>
                    Refresh
                  </button>
                </div>
                {roomsLoading && rooms.length === 0 && <div className="spinner" />}
                {!roomsLoading && rooms.length === 0 && (
                  <p className="muted small" style={{ margin: 0 }}>
                    No active listening rooms right now. Start one above!
                  </p>
                )}
                <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                  {rooms.map((r) => (
                    <div
                      key={r.id}
                      className="row between gap"
                      style={{
                        padding: "10px 12px",
                        borderRadius: 10,
                        background: "var(--surface-2, var(--bg-3))",
                      }}
                    >
                      <div className="row gap" style={{ minWidth: 0, flex: 1 }}>
                        <Cover src={r.track?.thumbnail} size={44} videoId={r.track?.videoId} />
                        <div className="track-text">
                          <div className="track-title" style={{ fontWeight: 600 }}>
                            {r.name}{" "}
                            <span className="muted small" style={{ fontFamily: "ui-monospace, monospace" }}>
                              #{r.code}
                            </span>
                          </div>
                          <div className="track-sub">
                            Host: {r.hostName} · {r.participants.length}{" "}
                            {r.participants.length === 1 ? "listener" : "listeners"}
                            {r.track ? ` · ${r.track.title}` : ""}
                          </div>
                        </div>
                      </div>
                      <button
                        className="btn small"
                        disabled={roomBusy}
                        onClick={() => void handleJoinRoom(r.code)}
                      >
                        Join
                      </button>
                    </div>
                  ))}
                </div>
              </section>
            </>
          )}
        </>
      )}

      {/* ================= COLLAB PLAYLISTS & BLENDS TAB ================= */}
      {tab === "collab" && (
        <>
          {activeCollab ? (
            <section>
              <div className="row between wrap" style={{ marginBottom: 12 }}>
                <button
                  className="btn small ghost"
                  onClick={() => {
                    setActiveCollab(null);
                    void loadPlaylists();
                  }}
                >
                  <BackIcon size={16} /> All playlists
                </button>
                <button
                  className="btn small ghost"
                  onClick={() => handleShareCode("collab", activeCollab.code, activeCollab.name)}
                >
                  Copy / Share code
                </button>
              </div>

              <div className="panel">
                <div className="row between wrap" style={{ marginBottom: 10 }}>
                  <div>
                    <h2 style={{ margin: 0 }}>{activeCollab.name}</h2>
                    {activeCollab.description && (
                      <p className="muted small" style={{ margin: "4px 0 0" }}>
                        {activeCollab.description}
                      </p>
                    )}
                  </div>
                  <div
                    style={{
                      fontFamily: "ui-monospace, monospace",
                      fontSize: 18,
                      fontWeight: 800,
                      letterSpacing: "0.12em",
                      padding: "5px 12px",
                      borderRadius: 10,
                      background: "var(--surface-2, var(--bg-3))",
                      border: "1px solid var(--border, var(--line))",
                    }}
                  >
                    {activeCollab.code}
                  </div>
                </div>

                <div className="row gap wrap" style={{ marginBottom: 14 }}>
                  {activeCollab.contributors.map((c) => (
                    <span key={c} className="pill">
                      {c}
                    </span>
                  ))}
                  <span className="muted small">
                    {activeCollab.tracks.length} {activeCollab.tracks.length === 1 ? "track" : "tracks"}
                  </span>
                </div>

                <div className="row gap wrap">
                  {activeCollab.tracks.length > 0 && (
                    <>
                      <button
                        className="btn small"
                        onClick={() => playTracks(activeCollab.tracks.map((t) => t.track))}
                      >
                        <PlayIcon size={14} /> Play all
                      </button>
                      <button
                        className="btn small ghost"
                        onClick={() => playTracks(shuffled(activeCollab.tracks.map((t) => t.track)))}
                      >
                        <ShuffleIcon size={14} /> Shuffle
                      </button>
                      <button
                        className="btn small ghost"
                        onClick={() => enqueue(activeCollab.tracks.map((t) => t.track), "end")}
                      >
                        <QueueIcon size={14} /> Queue all
                      </button>
                    </>
                  )}
                  <button
                    className="btn small ghost"
                    disabled={!curTrack}
                    onClick={handleAddCurrentToCollab}
                  >
                    <PlusIcon size={14} /> Add current song
                  </button>
                </div>
              </div>

              <div className="panel">
                {activeCollab.tracks.length === 0 ? (
                  <p className="muted small" style={{ margin: 0 }}>
                    No tracks yet. Add the currently playing song above!
                  </p>
                ) : (
                  <div className="track-list">
                    {activeCollab.tracks.map((item, idx) => (
                      <TrackRow
                        key={item.id}
                        track={item.track}
                        onPlay={() => playTracks(activeCollab.tracks.map((t) => t.track), idx)}
                        trailing={
                          <div className="row" style={{ gap: 6, flexShrink: 0 }}>
                            <span className="pill" title={`Added by ${item.addedBy}`}>
                              {item.addedBy}
                            </span>
                            <button
                              className="icon-btn"
                              aria-label="Remove track"
                              title="Remove from collaborative playlist"
                              onClick={() => void handleRemoveCollabTrack(item.id)}
                            >
                              <TrashIcon size={16} />
                            </button>
                          </div>
                        }
                      />
                    ))}
                  </div>
                )}
              </div>
            </section>
          ) : (
            <>
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns: "repeat(auto-fit, minmax(260px, 1fr))",
                  gap: 14,
                  marginBottom: 16,
                }}
              >
                <form className="panel" onSubmit={handleCreateCollab} style={{ marginBottom: 0 }}>
                  <h2>New Collaborative Playlist</h2>
                  <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                    <input
                      className="input"
                      placeholder="Playlist name"
                      value={collabName}
                      onChange={(e) => setCollabName(e.target.value)}
                    />
                    <input
                      className="input"
                      placeholder="Description (optional)"
                      value={collabDesc}
                      onChange={(e) => setCollabDesc(e.target.value)}
                    />
                    <button
                      className="btn small"
                      type="submit"
                      disabled={collabBusy || !collabName.trim()}
                      style={{ alignSelf: "flex-start" }}
                    >
                      <PlusIcon size={15} /> Create playlist
                    </button>
                  </div>
                </form>

                <form
                  className="panel"
                  onSubmit={(e) => {
                    e.preventDefault();
                    void handleJoinCollab(collabCodeInput);
                  }}
                  style={{ marginBottom: 0 }}
                >
                  <h2>Open by Code</h2>
                  <p className="muted small" style={{ marginTop: 0 }}>
                    Open a shared playlist or blend with its 6-character code.
                  </p>
                  <div className="row gap">
                    <input
                      className="input grow"
                      placeholder="6-char code"
                      maxLength={8}
                      value={collabCodeInput}
                      onChange={(e) => setCollabCodeInput(e.target.value.toUpperCase())}
                      style={{ fontFamily: "ui-monospace, monospace", letterSpacing: "0.08em" }}
                    />
                    <button
                      className="btn small"
                      type="submit"
                      disabled={collabBusy || collabCodeInput.trim().length < 4}
                    >
                      Open
                    </button>
                  </div>
                </form>

                <form
                  className="panel"
                  onSubmit={handleCreateBlend}
                  style={{
                    marginBottom: 0,
                    background:
                      "linear-gradient(135deg, color-mix(in srgb, var(--accent) 14%, var(--surface, var(--bg-2))) 0%, var(--surface, var(--bg-2)) 100%)",
                  }}
                >
                  <h2>Create Shared Blend</h2>
                  <p className="muted small" style={{ marginTop: 0 }}>
                    Interleaves your queue, recent history, and liked songs with a friend.
                  </p>
                  <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                    <input
                      className="input"
                      placeholder="Friend's name (e.g. Alex)"
                      value={blendFriend}
                      onChange={(e) => setBlendFriend(e.target.value)}
                    />
                    <input
                      className="input"
                      placeholder="Blend title (optional)"
                      value={blendTitle}
                      onChange={(e) => setBlendTitle(e.target.value)}
                    />
                    <button
                      className="btn small"
                      type="submit"
                      disabled={blendBusy}
                      style={{ alignSelf: "flex-start" }}
                    >
                      {blendBusy ? "Blending…" : "Create Shared Blend"}
                    </button>
                  </div>
                </form>
              </div>

              <section className="panel">
                <div className="row between" style={{ marginBottom: 10 }}>
                  <h2 style={{ margin: 0 }}>Shared Playlists &amp; Blends</h2>
                  <button className="btn small ghost" onClick={() => void loadPlaylists()}>
                    Refresh
                  </button>
                </div>
                {playlistsLoading && playlists.length === 0 && <div className="spinner" />}
                {!playlistsLoading && playlists.length === 0 && (
                  <p className="muted small" style={{ margin: 0 }}>
                    No collaborative playlists or blends yet. Create one above!
                  </p>
                )}
                <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                  {playlists.map((pl) => (
                    <button
                      key={pl.id}
                      type="button"
                      className="row between gap"
                      onClick={() => setActiveCollab(pl)}
                      style={{
                        width: "100%",
                        textAlign: "left",
                        padding: "10px 12px",
                        borderRadius: 10,
                        background: "var(--surface-2, var(--bg-3))",
                      }}
                    >
                      <div className="row gap" style={{ minWidth: 0, flex: 1 }}>
                        <Cover
                          src={pl.tracks[0]?.track.thumbnail}
                          size={44}
                          videoId={pl.tracks[0]?.track.videoId}
                        />
                        <div className="track-text">
                          <div className="track-title" style={{ fontWeight: 600 }}>
                            {pl.name}{" "}
                            <span className="muted small" style={{ fontFamily: "ui-monospace, monospace" }}>
                              #{pl.code}
                            </span>
                          </div>
                          <div className="track-sub">
                            {pl.tracks.length} {pl.tracks.length === 1 ? "track" : "tracks"} ·{" "}
                            {pl.contributors.join(", ")}
                          </div>
                        </div>
                      </div>
                      <span className="pill">Open</span>
                    </button>
                  ))}
                </div>
              </section>
            </>
          )}
        </>
      )}
    </div>
  );
}
