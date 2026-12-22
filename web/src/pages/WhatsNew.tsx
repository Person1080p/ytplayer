import { useCallback, useEffect, useState } from "react";
import { useNavigate } from "react-router-dom";
import { api, isNotConnected, type FollowedArtist, type NewRelease } from "../lib/api";
import { useStore } from "../lib/store";
import { Cover } from "../components/TrackRow";
import { ChevronDown, ChevronUp, PlusIcon } from "../components/Icons";

function kindLabel(kind: string): string {
  const k = (kind || "").toLowerCase();
  if (k === "ep") return "EP";
  if (k === "single") return "Single";
  if (k === "album") return "Album";
  return kind ? kind.charAt(0).toUpperCase() + kind.slice(1) : "Release";
}

export default function WhatsNew() {
  const nav = useNavigate();
  const toast = useStore((s) => s.toastMsg);

  const [releases, setReleases] = useState<NewRelease[] | null>(null);
  const [unseenCount, setUnseenCount] = useState(0);
  const [followed, setFollowed] = useState<FollowedArtist[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [checking, setChecking] = useState(false);
  const [seeding, setSeeding] = useState(false);
  const [markingAll, setMarkingAll] = useState(false);
  const [followName, setFollowName] = useState("");
  const [followingBusy, setFollowingBusy] = useState(false);
  const [followedOpen, setFollowedOpen] = useState(false);

  const load = useCallback(async () => {
    setError(null);
    try {
      const [wn, fa] = await Promise.all([api.whatsNew(), api.followedArtists()]);
      setReleases(wn.releases);
      setUnseenCount(wn.unseenCount);
      setFollowed(fa.artists);
    } catch (e) {
      if (!isNotConnected(e)) setError((e as Error).message);
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void load();
  }, [load]);

  const checkReleases = async () => {
    setChecking(true);
    try {
      const res = await api.refreshWhatsNew();
      setReleases(res.releases);
      setUnseenCount(res.unseenCount);
      toast(`Checked ${res.checked} ${res.checked === 1 ? "artist" : "artists"} · ${res.unseenCount} unseen`);
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setChecking(false);
    }
  };

  const seedFromLibrary = async () => {
    setSeeding(true);
    try {
      const res = await api.seedFollowedFromLibrary();
      toast(res.added > 0 ? `Followed ${res.added} library artists (${res.total} total)` : `All top library artists already followed (${res.total})`);
      await load();
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setSeeding(false);
    }
  };

  const markAllSeen = async () => {
    setMarkingAll(true);
    try {
      const res = await api.markReleaseSeen({ all: true });
      setUnseenCount(res.unseenCount);
      setReleases((prev) => prev?.map((r) => ({ ...r, seen: true })) ?? prev);
      toast("Marked all releases as seen");
    } catch (e) {
      toast((e as Error).message);
    } finally {
      setMarkingAll(false);
    }
  };

  const markOneSeen = async (id: string) => {
    try {
      const res = await api.markReleaseSeen({ id });
      setUnseenCount(res.unseenCount);
      setReleases((prev) => prev?.map((r) => (r.id === id ? { ...r, seen: true } : r)) ?? prev);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  const openRelease = (rel: NewRelease) => {
    if (!rel.seen) {
      void markOneSeen(rel.id);
    }
    if (rel.browseId) {
      nav(`/collection/${encodeURIComponent(rel.browseId)}?title=${encodeURIComponent(rel.title)}`);
    } else {
      nav(`/search?q=${encodeURIComponent(`${rel.artistName} ${rel.title}`)}`);
    }
  };

  const handleFollowByName = async (e: React.FormEvent) => {
    e.preventDefault();
    const name = followName.trim();
    if (!name) return;
    setFollowingBusy(true);
    try {
      const res = await api.followArtist({ name });
      setFollowName("");
      toast(`Following ${res.artist.name}`);
      await load();
    } catch (err) {
      toast((err as Error).message);
    } finally {
      setFollowingBusy(false);
    }
  };

  const handleUnfollow = async (artist: FollowedArtist) => {
    try {
      await api.unfollowArtist(artist.channelId);
      setFollowed((prev) => prev.filter((a) => a.channelId !== artist.channelId));
      toast(`Unfollowed ${artist.name}`);
    } catch (e) {
      toast((e as Error).message);
    }
  };

  return (
    <div className="page">
      <div className="row between wrap" style={{ marginBottom: 10 }}>
        <div>
          <h1 style={{ margin: "4px 0 2px", display: "flex", alignItems: "center", gap: 10 }}>
            What&apos;s New
            {unseenCount > 0 && (
              <span
                className="pill"
                style={{ background: "var(--accent)", color: "#fff", fontSize: 12 }}
              >
                {unseenCount} new
              </span>
            )}
          </h1>
          <p className="muted small" style={{ margin: 0 }}>
            New albums, singles, and EPs from artists you follow.
          </p>
        </div>
      </div>

      {/* Top Action Bar */}
      <div className="row gap wrap" style={{ marginBottom: 14 }}>
        <button className="btn small" disabled={checking} onClick={checkReleases}>
          {checking ? "Checking…" : "Check for releases"}
        </button>
        <button className="btn small ghost" disabled={seeding} onClick={seedFromLibrary}>
          {seeding ? "Adding…" : "Follow top library artists"}
        </button>
        <button
          className="btn small ghost"
          disabled={markingAll || unseenCount === 0}
          onClick={markAllSeen}
        >
          {markingAll ? "Marking…" : "Mark all seen"}
        </button>
      </div>

      {/* Quick Follow Artist by Name */}
      <form className="panel row gap" onSubmit={handleFollowByName} style={{ padding: "12px 14px" }}>
        <input
          className="input grow"
          placeholder="Follow artist by name…"
          value={followName}
          onChange={(e) => setFollowName(e.target.value)}
        />
        <button className="btn small" type="submit" disabled={followingBusy || !followName.trim()}>
          <PlusIcon size={16} /> {followingBusy ? "Following…" : "Follow"}
        </button>
      </form>

      {error && <p className="error">{error}</p>}
      {loading && !releases && <div className="spinner" />}

      {/* Releases Feed */}
      {releases && releases.length === 0 && !loading && (
        <div className="panel">
          <p className="muted" style={{ margin: 0 }}>
            No releases found yet. Follow artists from their artist pages or click{" "}
            <strong>Follow top library artists</strong>, then tap <strong>Check for releases</strong>.
          </p>
        </div>
      )}

      {releases && releases.length > 0 && (
        <section style={{ display: "flex", flexDirection: "column", gap: 8, marginBottom: 20 }}>
          {releases.map((rel) => (
            <div
              key={rel.id}
              className="panel row gap"
              style={{
                marginBottom: 0,
                padding: "10px 12px",
                gap: 12,
                borderColor: !rel.seen
                  ? "color-mix(in srgb, var(--accent) 45%, var(--border, var(--line)))"
                  : undefined,
              }}
            >
              <button
                type="button"
                className="track-main"
                onClick={() => openRelease(rel)}
                style={{ padding: 0 }}
              >
                <div style={{ position: "relative", flexShrink: 0 }}>
                  <Cover src={rel.thumbnail} size={58} />
                  {!rel.seen && (
                    <span
                      title="Unseen release"
                      style={{
                        position: "absolute",
                        top: -3,
                        left: -3,
                        width: 11,
                        height: 11,
                        borderRadius: "50%",
                        background: "var(--accent)",
                        border: "2px solid var(--surface, var(--bg-2))",
                      }}
                    />
                  )}
                </div>
                <div className="track-text">
                  <div className="track-title" style={{ fontSize: 15, fontWeight: 600 }}>
                    {rel.title}
                  </div>
                  <div className="row gap wrap" style={{ marginTop: 3 }}>
                    <span className="muted small">{rel.artistName}</span>
                    <span
                      className="pill"
                      style={{ fontSize: 11, padding: "1px 8px", color: "var(--text)" }}
                    >
                      {kindLabel(rel.kind)}
                    </span>
                    {rel.year && <span className="muted small">{rel.year}</span>}
                  </div>
                </div>
              </button>
              <div className="row gap" style={{ flexShrink: 0 }}>
                <button
                  type="button"
                  className="btn small ghost hide-mobile"
                  onClick={() =>
                    nav(
                      rel.artistId
                        ? `/artist/${encodeURIComponent(rel.artistId)}`
                        : `/artist?name=${encodeURIComponent(rel.artistName)}`,
                    )
                  }
                >
                  Artist
                </button>
                {!rel.seen && (
                  <button
                    type="button"
                    className="btn small ghost"
                    onClick={() => markOneSeen(rel.id)}
                  >
                    Mark seen
                  </button>
                )}
              </div>
            </div>
          ))}
        </section>
      )}

      {/* Collapsible Followed Artists List */}
      <section className="panel" style={{ padding: "12px 16px" }}>
        <button
          type="button"
          className="row between"
          onClick={() => setFollowedOpen((v) => !v)}
          aria-expanded={followedOpen}
          style={{ width: "100%", padding: "4px 0" }}
        >
          <span style={{ fontWeight: 700, fontSize: 16 }}>
            Followed artists ({followed.length})
          </span>
          {followedOpen ? <ChevronUp size={18} /> : <ChevronDown size={18} />}
        </button>

        {followedOpen && (
          <div style={{ marginTop: 12, display: "flex", flexDirection: "column", gap: 6 }}>
            {followed.length === 0 ? (
              <p className="muted small" style={{ margin: 0 }}>
                You aren&apos;t following any artists yet.
              </p>
            ) : (
              followed.map((artist) => (
                <div
                  key={artist.channelId}
                  className="row between gap"
                  style={{
                    padding: "6px 8px",
                    borderRadius: 10,
                    background: "var(--surface-2, var(--bg-3))",
                  }}
                >
                  <button
                    type="button"
                    className="track-main"
                    style={{ padding: 0 }}
                    onClick={() =>
                      nav(
                        artist.channelId
                          ? `/artist/${encodeURIComponent(artist.channelId)}`
                          : `/artist?name=${encodeURIComponent(artist.name)}`,
                      )
                    }
                  >
                    <Cover src={artist.thumbnail} size={38} round />
                    <div className="track-text">
                      <div className="track-title">{artist.name}</div>
                    </div>
                  </button>
                  <button
                    type="button"
                    className="btn small ghost danger"
                    onClick={() => handleUnfollow(artist)}
                  >
                    Unfollow
                  </button>
                </div>
              ))
            )}
          </div>
        )}
      </section>
    </div>
  );
}
