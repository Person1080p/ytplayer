import Foundation
import YTPCore

/// `settings` table as `KeyValueStore`.
public final class SettingsRepository: KeyValueStore, Sendable {
    let db: SQLiteDatabase
    public init(db: SQLiteDatabase) { self.db = db }

    public func string(_ key: String) -> String? {
        (try? db.queryOne("SELECT value FROM settings WHERE key=?1", [key]))?[0].text
    }

    public func set(_ key: String, _ value: String?) {
        if let value {
            _ = try? db.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [key, value])
        } else {
            _ = try? db.execute("DELETE FROM settings WHERE key=?1", [key])
        }
    }

    public func deleteAll(withPrefix prefix: String) {
        let escaped = prefix.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        _ = try? db.execute("DELETE FROM settings WHERE key LIKE ?1 ESCAPE '\\'", [escaped + "%"])
    }
}

/// `api_cache` table as `ResponseCacheStore`.
public final class ResponseCacheRepository: ResponseCacheStore, Sendable {
    let db: SQLiteDatabase
    public init(db: SQLiteDatabase) { self.db = db }

    public func entry(_ key: String) -> (value: String, expiresAt: Int)? {
        guard let row = try? db.queryOne("SELECT value, expires_at FROM api_cache WHERE key=?1", [key]),
              let value = row[0].text, let exp = row[1].int else { return nil }
        return (value, Int(exp))
    }

    public func put(_ key: String, value: String, expiresAt: Int) {
        _ = try? db.execute("""
            INSERT INTO api_cache(key, value, expires_at) VALUES(?1,?2,?3)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value, expires_at=excluded.expires_at
            """, [key, value, expiresAt])
    }

    public func purge(before: Int) {
        _ = try? db.execute("DELETE FROM api_cache WHERE expires_at < ?1", [before])
    }
}

/// `tracks` table (upsert rules of spec-server 4.3).
public final class TrackRepository: TrackStore, Sendable {
    let db: SQLiteDatabase
    let clock: any Clock
    public init(db: SQLiteDatabase, clock: any Clock) { self.db = db; self.clock = clock }

    public func upsert(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let now = clock.unixNow()
        _ = try? db.transaction {
            for t in tracks {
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
        }
    }

    public func track(_ videoId: String) -> Track? {
        guard let r = try? db.queryOne("SELECT video_id,title,artist,album,duration,thumbnail FROM tracks WHERE video_id=?1", [videoId])
        else { return nil }
        return Self.track(from: r)
    }

    /// Row with columns (video_id, title, artist, album, duration, thumbnail) starting at `offset`.
    public static func track(from r: SQLRow, offset: Int = 0) -> Track? {
        guard let id = r[offset].text else { return nil }
        return Track(videoId: id, title: r[offset + 1].text ?? "", artist: r[offset + 2].text ?? "",
                     album: r[offset + 3].text, duration: r[offset + 4].int.map { Int($0) }, thumbnail: r[offset + 5].text)
    }
}
