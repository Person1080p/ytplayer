import { Link, useNavigate } from "react-router-dom";
import type { HomeItem, Shelf, Track } from "../lib/api";
import { playRadio, playTracks } from "../lib/player";
import { usePressMenu } from "../lib/pressMenu";
import { currentTrack, useStore } from "../lib/store";
import { MoreIcon, PlayIcon } from "./Icons";
import { Cover } from "./TrackRow";

/** Where a card leads: artist page, album/playlist, or (for songs) nowhere — songs play. */
export function itemLink(item: HomeItem): string | null {
  if (item.kind === "artist") {
    return item.browseId ? `/artist/${encodeURIComponent(item.browseId)}` : `/artist?name=${encodeURIComponent(item.title)}`;
  }
  const id = item.playlistId ?? item.browseId;
  if (!item.track && id) return `/collection/${encodeURIComponent(id)}?title=${encodeURIComponent(item.title)}`;
  return null;
}

/** "Go to artist" for a song, which only knows the artist's name. */
export function artistLink(artist: string) {
  const first = artist.split(/,| & | feat\. | ft\. /i)[0].trim();
  return `/artist?name=${encodeURIComponent(first)}`;
}

export function Card({ item, size = 148, onPlay }: { item: HomeItem; size?: number; onPlay?: () => void }) {
  const nav = useNavigate();
  const openMenu = useStore((s) => s.openMenu);
  const link = itemLink(item);
  const track = item.track;
  const press = usePressMenu(track ? () => openMenu(track) : null);
  return (
    <div className="card" style={{ width: size }}>
      <button
        className="card-btn"
        onClick={() => {
          if (item.track) (onPlay ?? (() => playRadio(item.track!)))();
          else if (link) nav(link);
        }}
        {...press}
      >
        <Cover src={item.thumbnail} size={size} round={item.kind === "artist"} videoId={item.track?.videoId ?? item.videoId} />
        <div className={`card-title ${item.kind === "artist" ? "center" : ""}`}>{item.title}</div>
        {item.subtitle && <div className={`card-sub ${item.kind === "artist" ? "center" : ""}`}>{item.subtitle}</div>}
      </button>
    </div>
  );
}

/** Compact song row for multi-row Quick Picks style shelves. */
function QuickPickRow({ item, track, onPlay }: { item: HomeItem; track: Track; onPlay: () => void }) {
  const openMenu = useStore((s) => s.openMenu);
  const playingId = useStore((s) => currentTrack(s)?.videoId);
  const isActive = playingId === track.videoId;
  const press = usePressMenu(() => openMenu(track));

  return (
    <div
      className={`shelf-song-row track-row ${isActive ? "active" : ""}`}
      style={{
        display: "flex",
        alignItems: "center",
        gap: 6,
        padding: "4px 2px",
        borderRadius: 10,
        minHeight: 56,
      }}
    >
      <button
        className="track-main"
        onClick={onPlay}
        {...press}
        style={{
          display: "flex",
          alignItems: "center",
          gap: 10,
          flex: 1,
          minWidth: 0,
          textAlign: "left",
          padding: 4,
        }}
      >
        <Cover src={item.thumbnail ?? track.thumbnail} size={46} videoId={track.videoId} />
        <div className="track-text" style={{ minWidth: 0, flex: 1 }}>
          <div className="track-title" style={isActive ? { color: "var(--accent)" } : undefined}>
            {item.title}
          </div>
          <div className="track-sub">{item.subtitle || track.artist}</div>
        </div>
      </button>
      <button
        className="icon-btn"
        aria-label="More"
        onClick={() => openMenu(track)}
        style={{ width: 34, height: 34 }}
      >
        <MoreIcon size={18} />
      </button>
    </div>
  );
}

/** A titled, horizontally scrolling row of cards, or a multi-row song grid (Quick Picks). */
export function ShelfView({ shelf, more }: { shelf: Shelf; more?: string | null }) {
  const songs = shelf.items.filter((i) => i.track);
  const allSongs = songs.length === shelf.items.length && songs.length > 0;
  // Quick-pick style shelves (all songs) play in order; single songs elsewhere start a radio.
  const playFrom = (item: HomeItem) =>
    allSongs && songs.length > 1
      ? () =>
          playTracks(
            songs.map((s) => s.track!),
            songs.indexOf(item),
          )
      : undefined;

  const rowCount = shelf.rows && shelf.rows >= 2 && allSongs ? shelf.rows : 0;

  // Group items into vertical columns of `rowCount` rows for horizontal Quick Picks scrolling.
  const columns: HomeItem[][] = [];
  if (rowCount >= 2) {
    for (let i = 0; i < shelf.items.length; i += rowCount) {
      columns.push(shelf.items.slice(i, i + rowCount));
    }
  }

  return (
    <section className="shelf">
      <div className="shelf-head">
        <h2>{shelf.title}</h2>
        <div className="row gap">
          {allSongs && songs.length > 1 && (
            <button className="btn small ghost" onClick={() => playTracks(songs.map((s) => s.track!))}>
              <PlayIcon size={14} /> Play all
            </button>
          )}
          {more && (
            <Link className="btn small ghost" to={more}>
              See all
            </Link>
          )}
        </div>
      </div>

      {rowCount >= 2 ? (
        <div
          className="shelf-scroll shelf-grid-rows"
          style={{
            display: "flex",
            gap: 14,
            overflowX: "auto",
            overscrollBehaviorX: "contain",
            scrollSnapType: "x proximity",
            paddingBottom: 6,
          }}
        >
          {columns.map((col, ci) => (
            <div
              key={ci}
              className="shelf-col"
              style={{
                flex: "0 0 min(320px, 84vw)",
                scrollSnapAlign: "start",
                display: "flex",
                flexDirection: "column",
                gap: 2,
                minWidth: 0,
              }}
            >
              {col.map((item, ri) => (
                <QuickPickRow
                  key={`${item.track!.videoId}-${ci}-${ri}`}
                  item={item}
                  track={item.track!}
                  onPlay={playFrom(item) ?? (() => playRadio(item.track!))}
                />
              ))}
            </div>
          ))}
        </div>
      ) : (
        <div className="shelf-scroll">
          {shelf.items.map((item, i) => (
            <Card key={i} item={item} onPlay={playFrom(item)} />
          ))}
        </div>
      )}
    </section>
  );
}
