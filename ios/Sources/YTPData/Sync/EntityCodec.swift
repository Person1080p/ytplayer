import Foundation
import YTPCore

/// Local read (for push) and apply (for pull and import) per entity (docs/SYNC.md §3.5, §4.4). Triggers are muted by the
/// caller while applying; `apply` only writes entity tables, never `sync_index`.
public struct EntityCodec: Sendable {
    public let db: SQLiteDatabase
    /// The server stores thumbnails in its native format, so only the phone maps them.
    let mapThumbnails: Bool
    public init(db: SQLiteDatabase, mapThumbnails: Bool = true) { self.db = db; self.mapThumbnails = mapThumbnails }

    func wire(_ t: Track?) -> Track? { mapThumbnails ? ThumbnailMapping.wire(t) : t }
    func local(_ t: Track?) -> Track? { mapThumbnails ? ThumbnailMapping.local(t) : t }
    func wireURL(_ s: String?) -> String? { mapThumbnails ? ThumbnailMapping.toWire(s) : s }
    func localURL(_ s: String?) -> String? { mapThumbnails ? ThumbnailMapping.toLocal(s) : s }

    public static let sep = "\u{1F}"

    public enum ReadResult: Sendable { case data(JSONValue), gone, invalid(String) }
    public enum ApplyResult: Sendable, Equatable { case applied, invalid(String) }

    // MARK: Validation

    static func validId(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }
    }
    static func validUID(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
    static func validTrack(_ t: Track?) -> Bool {
        guard let t else { return true }
        return validId(t.videoId) && t.title.count <= 1000 && t.artist.count <= 1000 && (t.thumbnail?.count ?? 0) <= 2048
    }

    static func decode<T: Decodable>(_ type: T.Type, _ v: JSONValue?) -> T? {
        guard let v, !v.isNull else { return nil }
        return try? JSONDecoder().decode(type, from: v.encoded())
    }

    static func json<T: Encodable>(_ v: T) -> JSONValue {
        guard let d = try? JSONEncoder().encode(v), let j = try? JSONValue.parse(d) else { return .null }
        return j
    }

    /// nil = fine.
    public static func validate(_ c: SyncChange) -> String? {
        guard let entity = SyncEntity(rawValue: c.entity) else { return "unknown entity" }
        if c.deleted { return keyError(entity, c.key) }
        switch entity {
        case .liked:
            guard let d = decode(LikedData.self, c.data) else { return "bad liked data" }
            guard (1...64).contains(d.provider.count), (1...512).contains(d.providerId.count) else { return "bad liked key" }
            guard d.title.count <= 1000, d.artist.count <= 1000 else { return "too long" }
            guard ["matched", "unmatched", "error", "deferred", "manual"].contains(d.status) else { return "bad status" }
            if let v = d.videoId, !validId(v) { return "bad video id" }
            guard c.key == d.provider + sep + d.providerId else { return "key mismatch" }
            guard validTrack(d.track) else { return "bad track" }
        case .playlist:
            guard let d = decode(PlaylistData.self, c.data) else { return "bad playlist data" }
            guard validUID(d.uid), d.uid == c.key else { return "bad playlist uid" }
            let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...200).contains(name.count) else { return "bad playlist name" }
            guard d.items.count <= 10_000, d.tracks.count <= 10_000, d.items.allSatisfy(validId), d.tracks.allSatisfy({ validTrack($0) }) else { return "bad playlist items" }
        case .linked:
            guard let d = decode(LinkedData.self, c.data), d.id == c.key, (1...128).contains(d.id.count),
                  d.id.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }) else { return "bad linked playlist" }
        case .spotify:
            guard let d = decode(SpotifyData.self, c.data), d.id == c.key, d.playlist.id == d.id, (1...64).contains(d.id.count),
                  d.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "bad spotify playlist" }
            guard d.playlist.tracks.allSatisfy({ validTrack($0) }) else { return "bad track" }
        case .history:
            guard let d = decode(HistoryData.self, c.data) else { return "bad history data" }
            guard ["main", "fresh"].contains(d.profile), validId(d.videoId), d.playedAt > 0, (1...32).contains(d.source.count),
                  c.key == [d.profile, d.videoId, String(d.playedAt)].joined(separator: sep), validTrack(d.track) else { return "bad history entry" }
        case .setting:
            guard SettingsKey.syncedSettingsKeys.contains(c.key), let d = decode(SettingData.self, c.data) else { return "bad setting" }
            if d.value.count > 8192 { return "setting too long" }
        }
        return nil
    }

    private static func keyError(_ e: SyncEntity, _ key: String) -> String? {
        switch e {
        case .liked: return key.contains(sep) ? nil : "bad liked key"
        case .playlist: return validUID(key) ? nil : "bad playlist uid"
        case .history: return key.split(separator: Character(sep), omittingEmptySubsequences: false).count == 3 ? nil : "bad history key"
        case .setting: return SettingsKey.syncedSettingsKeys.contains(key) ? nil : "bad setting"
        case .linked, .spotify: return key.isEmpty ? "bad key" : nil
        }
    }

    // MARK: Read (push)

    func track(_ videoId: String?) -> Track? {
        guard let videoId else { return nil }
        guard let r = try? db.queryOne("SELECT video_id,title,artist,album,duration,thumbnail FROM tracks WHERE video_id=?1", [videoId]) else { return nil }
        return TrackRepository.track(from: r)
    }

    public func read(entity: String, key: String) -> ReadResult {
        guard let e = SyncEntity(rawValue: entity) else { return .invalid("unknown entity") }
        let parts = key.split(separator: Character(Self.sep), omittingEmptySubsequences: false).map(String.init)
        do {
            switch e {
            case .liked:
                guard parts.count == 2 else { return .invalid("bad key") }
                guard let r = try db.queryOne("SELECT title,artist,album,duration,video_id,status,added_at FROM liked WHERE provider=?1 AND provider_id=?2", [parts[0], parts[1]])
                else { return .gone }
                let vid = r[4].text
                return .data(Self.json(LikedData(provider: parts[0], providerId: parts[1], title: r[0].text ?? "", artist: r[1].text ?? "",
                                                 album: r[2].text, duration: r[3].int.map { Int($0) }, videoId: vid, status: r[5].text ?? "unmatched",
                                                 addedAt: Int(r[6].int ?? 0), track: wire(track(vid)))))
            case .playlist:
                guard let r = try db.queryOne("SELECT id,name,created_at,updated_at FROM playlists WHERE uid=?1", [key]) else { return .gone }
                let id = r[0].int ?? 0
                let items = try db.query("SELECT video_id FROM playlist_items WHERE playlist_id=?1 ORDER BY pos", [id]).compactMap { $0[0].text }
                var seen = Set<String>()
                let tracks = items.filter { seen.insert($0).inserted }.compactMap { wire(track($0)) }
                return .data(Self.json(PlaylistData(uid: key, name: r[1].text ?? "", createdAt: Int(r[2].int ?? 0), updatedAt: Int(r[3].int ?? 0), items: items, tracks: tracks)))
            case .linked:
                guard let r = try db.queryOne("SELECT title,subtitle,thumbnail,added_at FROM linked_playlists WHERE id=?1", [key]) else { return .gone }
                return .data(Self.json(LinkedData(id: key, title: r[0].text ?? "", subtitle: r[1].text, thumbnail: wireURL(r[2].text), addedAt: Int(r[3].int ?? 0))))
            case .spotify:
                guard let r = try db.queryOne("SELECT name,owner,thumbnail,count,data,synced_at,added_at FROM spotify_playlists WHERE id=?1", [key]) else { return .gone }
                guard var p = try? JSONDecoder().decode(SpotifyPlaylist.self, from: Data((r[4].text ?? "").utf8)) else { return .invalid("undecodable spotify data") }
                p.tracks = p.tracks.map { wire($0)! }
                return .data(Self.json(SpotifyData(id: key, name: r[0].text ?? "", owner: r[1].text, thumbnail: r[2].text, count: Int(r[3].int ?? 0),
                                                   syncedAt: Int(r[5].int ?? 0), addedAt: Int(r[6].int ?? 0), playlist: p)))
            case .history:
                guard parts.count == 3, let at = Int(parts[2]) else { return .invalid("bad key") }
                guard let r = try db.queryOne("SELECT source FROM history WHERE profile=?1 AND video_id=?2 AND played_at=?3 LIMIT 1", [parts[0], parts[1], at])
                else { return .gone }
                return .data(Self.json(HistoryData(profile: parts[0], videoId: parts[1], playedAt: at, source: r[0].text ?? "", track: wire(track(parts[1])))))
            case .setting:
                guard let r = try db.queryOne("SELECT value FROM settings WHERE key=?1", [key]) else { return .gone }
                return .data(Self.json(SettingData(value: r[0].text ?? "")))
            }
        } catch {
            return .invalid("read failed")
        }
    }

    // MARK: Apply (pull, import)

    func upsertTrack(_ t: Track?, now: Int) throws {
        guard let t = local(t) else { return }
        try db.execute("""
            INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at) VALUES(?1,?2,?3,?4,?5,?6,?7)
            ON CONFLICT(video_id) DO UPDATE SET
              title=excluded.title,
              artist=CASE WHEN excluded.artist<>'' THEN excluded.artist ELSE tracks.artist END,
              album=COALESCE(excluded.album, tracks.album),
              duration=COALESCE(excluded.duration, tracks.duration),
              thumbnail=COALESCE(excluded.thumbnail, tracks.thumbnail),
              updated_at=excluded.updated_at
            """, [t.videoId, t.title, t.artist, t.album, t.duration, t.thumbnail, now])
    }

    /// Validates and applies one remote change to the entity tables. Call inside a muted transaction.
    public func apply(_ c: SyncChange, now: Int) throws -> ApplyResult {
        if let err = Self.validate(c) { return .invalid(err) }
        guard let e = SyncEntity(rawValue: c.entity) else { return .invalid("unknown entity") }
        let parts = c.key.split(separator: Character(Self.sep), omittingEmptySubsequences: false).map(String.init)
        if c.deleted {
            switch e {
            case .liked: try db.execute("DELETE FROM liked WHERE provider=?1 AND provider_id=?2", [parts[0], parts[1]])
            case .playlist:
                try db.execute("DELETE FROM playlist_items WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?1)", [c.key])
                try db.execute("DELETE FROM playlists WHERE uid=?1", [c.key])
            case .linked: try db.execute("DELETE FROM linked_playlists WHERE id=?1", [c.key])
            case .spotify: try db.execute("DELETE FROM spotify_playlists WHERE id=?1", [c.key])
            case .history: try db.execute("DELETE FROM history WHERE profile=?1 AND video_id=?2 AND played_at=?3", [parts[0], parts[1], Int(parts[2]) ?? 0])
            case .setting: try db.execute("DELETE FROM settings WHERE key=?1", [c.key])
            }
            return .applied
        }
        switch e {
        case .liked:
            let d = Self.decode(LikedData.self, c.data)!
            try upsertTrack(d.track, now: now)
            try db.execute("""
                INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
                ON CONFLICT(provider,provider_id) DO UPDATE SET title=excluded.title, artist=excluded.artist, album=excluded.album,
                  duration=excluded.duration, video_id=excluded.video_id, status=excluded.status, added_at=excluded.added_at
                """, [d.provider, d.providerId, d.title, d.artist, d.album, d.duration, d.videoId, d.status, d.addedAt])
        case .playlist:
            let d = Self.decode(PlaylistData.self, c.data)!
            for t in d.tracks { try upsertTrack(t, now: now) }
            let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var id = try db.queryOne("SELECT id FROM playlists WHERE uid=?1", [d.uid])?[0].int
            if let existing = id {
                try db.execute("UPDATE playlists SET name=?1, created_at=?2, updated_at=?3 WHERE id=?4", [name, d.createdAt, d.updatedAt, existing])
            } else {
                try db.execute("INSERT INTO playlists(name,created_at,updated_at,uid) VALUES(?1,?2,?3,?4)", [name, d.createdAt, d.updatedAt, d.uid])
                id = db.lastInsertRowID
            }
            try db.execute("DELETE FROM playlist_items WHERE playlist_id=?1", [id!])
            for (i, v) in d.items.enumerated() { try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)", [id!, i, v]) }
        case .linked:
            let d = Self.decode(LinkedData.self, c.data)!
            try db.execute("""
                INSERT INTO linked_playlists(id,title,subtitle,thumbnail,added_at) VALUES(?1,?2,?3,?4,?5)
                ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail, added_at=excluded.added_at
                """, [d.id, d.title.isEmpty ? "Playlist" : d.title, d.subtitle, localURL(d.thumbnail), d.addedAt])
        case .spotify:
            var d = Self.decode(SpotifyData.self, c.data)!
            d.playlist.tracks = d.playlist.tracks.map { local($0)! }
            for t in d.playlist.tracks { try upsertTrack(t, now: now) }
            let blob = String(decoding: try JSONEncoder().encode(d.playlist), as: UTF8.self)
            try db.execute("""
                INSERT INTO spotify_playlists(id,name,owner,thumbnail,count,data,synced_at,added_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name, owner=excluded.owner, thumbnail=excluded.thumbnail, count=excluded.count,
                  data=excluded.data, synced_at=excluded.synced_at, added_at=excluded.added_at
                """, [d.id, d.name, d.owner, d.thumbnail, d.count, blob, d.syncedAt, d.addedAt])
        case .history:
            let d = Self.decode(HistoryData.self, c.data)!
            try upsertTrack(d.track, now: now)
            try db.execute("""
                INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile)
                SELECT ?1,?2,?3,2,2,?4 WHERE NOT EXISTS (SELECT 1 FROM history WHERE profile=?4 AND video_id=?1 AND played_at=?2)
                """, [d.videoId, d.playedAt, d.source, d.profile])
        case .setting:
            let d = Self.decode(SettingData.self, c.data)!
            try db.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [c.key, d.value])
        }
        return .applied
    }

    /// §4.6: a pending local playlist with the same name and items as the remote one takes the remote uid.
    /// Call inside a muted transaction, before applying a remote playlist whose uid is unknown locally.
    func adoptLocalPlaylist(matching d: PlaylistData) throws -> Bool {
        let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rows = try db.query("""
            SELECT p.id, p.uid FROM playlists p
            JOIN sync_index s ON s.entity='playlist' AND s.key=p.uid AND s.pending=1 AND s.deleted=0
            WHERE lower(trim(p.name))=?1
            """, [name])
        for r in rows {
            guard let id = r[0].int, let old = r[1].text else { continue }
            let items = try db.query("SELECT video_id FROM playlist_items WHERE playlist_id=?1 ORDER BY pos", [id]).compactMap { $0[0].text }
            if items == d.items {
                try db.execute("UPDATE playlists SET uid=?1 WHERE id=?2", [d.uid, id])
                try db.execute("DELETE FROM sync_index WHERE entity='playlist' AND key=?1", [old])
                return true
            }
        }
        return false
    }

    func playlistExists(uid: String) -> Bool {
        ((try? db.queryOne("SELECT 1 FROM playlists WHERE uid=?1", [uid])) ?? nil) != nil
    }
}
