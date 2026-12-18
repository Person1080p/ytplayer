import Foundation
import YTPCore

/// Tracks explicitly downloaded by the user (`pinned_downloads` table) so cache purge keeps them offline.
public final class PinnedDownloadStore: Sendable {
    private let db: SQLiteDatabase
    private let clock: any Clock
    private let changes: ChangeBroadcaster

    public init(db: SQLiteDatabase, clock: any Clock = SystemClock(), changes: ChangeBroadcaster) {
        self.db = db
        self.clock = clock
        self.changes = changes
    }

    public func pin(videoId: String, collectionId: String? = nil) {
        guard !videoId.isEmpty else { return }
        let now = clock.unixNow()
        _ = try? db.execute("""
            INSERT INTO pinned_downloads(video_id, collection_id, added_at) VALUES(?1, ?2, ?3)
            ON CONFLICT(video_id) DO UPDATE SET
              collection_id = COALESCE(excluded.collection_id, pinned_downloads.collection_id),
              added_at = excluded.added_at
            """, [videoId, collectionId, now])
        changes.publish(.downloads)
    }

    public func pin(videoIds: [String], collectionId: String? = nil) {
        let valid = videoIds.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return }
        let now = clock.unixNow()
        _ = try? db.transaction {
            for id in valid {
                try db.execute("""
                    INSERT INTO pinned_downloads(video_id, collection_id, added_at) VALUES(?1, ?2, ?3)
                    ON CONFLICT(video_id) DO UPDATE SET
                      collection_id = COALESCE(excluded.collection_id, pinned_downloads.collection_id),
                      added_at = excluded.added_at
                    """, [id, collectionId, now])
            }
        }
        changes.publish(.downloads)
    }

    public func unpin(videoId: String) {
        guard !videoId.isEmpty else { return }
        let removed = (try? db.execute("DELETE FROM pinned_downloads WHERE video_id = ?1", [videoId])) ?? 0
        if removed > 0 { changes.publish(.downloads) }
    }

    public func unpin(collectionId: String) {
        guard !collectionId.isEmpty else { return }
        let removed = (try? db.execute("DELETE FROM pinned_downloads WHERE collection_id = ?1", [collectionId])) ?? 0
        if removed > 0 { changes.publish(.downloads) }
    }

    public func unpinAll() {
        let removed = (try? db.execute("DELETE FROM pinned_downloads")) ?? 0
        if removed > 0 { changes.publish(.downloads) }
    }

    public func isPinned(_ videoId: String) -> Bool {
        guard !videoId.isEmpty else { return false }
        return (try? db.queryOne("SELECT 1 FROM pinned_downloads WHERE video_id = ?1 LIMIT 1", [videoId])) != nil
    }

    public func allPinnedIDs() -> Set<String> {
        let rows = (try? db.query("SELECT video_id FROM pinned_downloads")) ?? []
        return Set(rows.compactMap { $0[0].text })
    }

    public func pinnedIDs(forCollection collectionId: String) -> [String] {
        guard !collectionId.isEmpty else { return [] }
        let rows = (try? db.query(
            "SELECT video_id FROM pinned_downloads WHERE collection_id = ?1 ORDER BY added_at DESC, video_id ASC",
            [collectionId]
        )) ?? []
        return rows.compactMap { $0[0].text }
    }

    public func allPinnedTracks(using tracks: any TrackStore) -> [Track] {
        let rows = (try? db.query("SELECT video_id FROM pinned_downloads ORDER BY added_at DESC, video_id ASC")) ?? []
        return rows.compactMap { row in
            guard let id = row[0].text else { return nil }
            return tracks.track(id)
        }
    }
}
