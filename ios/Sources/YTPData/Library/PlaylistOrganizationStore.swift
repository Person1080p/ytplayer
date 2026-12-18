import Foundation
import YTPCore

/// Manages playlist folders, custom playlist metadata (description, custom cover, folder, pin),
/// pinned library items, duplicate detection, and library sorting/grouping helpers.
public final class PlaylistOrganizationStore: Sendable {
    let db: SQLiteDatabase
    let clock: any Clock
    let changes: ChangeBroadcaster

    public init(db: SQLiteDatabase, clock: any Clock = SystemClock(), changes: ChangeBroadcaster) {
        self.db = db
        self.clock = clock
        self.changes = changes
    }

    // MARK: - Playlist Folders

    public func folders() -> [PlaylistFolder] {
        let rows = (try? db.query(
            "SELECT id, name, sort_order, created_at FROM playlist_folders ORDER BY sort_order ASC, id ASC"
        )) ?? []
        return rows.map { r in
            PlaylistFolder(
                id: Int(r[0].int ?? 0),
                name: r[1].text ?? "",
                sortOrder: Int(r[2].int ?? 0),
                createdAt: Int(r[3].int ?? 0)
            )
        }
    }

    @discardableResult
    public func createFolder(name: String) throws -> PlaylistFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw YTPError.badRequest("Folder name required") }
        let now = clock.unixNow()
        let folder: PlaylistFolder = try db.transaction {
            let nextOrder = Int(try db.queryOne("SELECT COALESCE(MAX(sort_order) + 1, 0) FROM playlist_folders")?[0].int ?? 0)
            try db.execute(
                "INSERT INTO playlist_folders(name, sort_order, created_at) VALUES(?1, ?2, ?3)",
                [trimmed, nextOrder, now]
            )
            let id = Int(db.lastInsertRowID)
            return PlaylistFolder(id: id, name: trimmed, sortOrder: nextOrder, createdAt: now)
        }
        changes.publish(.playlistMeta)
        return folder
    }

    public func renameFolder(id: Int, name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw YTPError.badRequest("Folder name required") }
        let changed = try db.execute("UPDATE playlist_folders SET name = ?1 WHERE id = ?2", [trimmed, id])
        guard changed > 0 else { throw YTPError.notFound("Folder not found") }
        changes.publish(.playlistMeta)
    }

    public func deleteFolder(id: Int) throws {
        try db.transaction {
            try db.execute("UPDATE playlist_meta SET folder_id = NULL WHERE folder_id = ?1", [id])
            try db.execute("DELETE FROM playlist_folders WHERE id = ?1", [id])
        }
        changes.publish(.playlistMeta)
    }

    // MARK: - Playlist Metadata

    public func meta(for playlistId: Int) -> PlaylistMeta {
        guard let r = try? db.queryOne(
            "SELECT playlist_id, description, cover_path, folder_id, pinned, pinned_at FROM playlist_meta WHERE playlist_id = ?1",
            [playlistId]
        ) else {
            return PlaylistMeta(playlistId: playlistId)
        }
        return Self.metaRow(r)
    }

    public func allMeta() -> [Int: PlaylistMeta] {
        let rows = (try? db.query(
            "SELECT playlist_id, description, cover_path, folder_id, pinned, pinned_at FROM playlist_meta"
        )) ?? []
        var out: [Int: PlaylistMeta] = [:]
        out.reserveCapacity(rows.count)
        for r in rows {
            let m = Self.metaRow(r)
            out[m.playlistId] = m
        }
        return out
    }

    public func updateMeta(playlistId: Int, description: String?, customCoverPath: String?, folderId: Int?) {
        let cleanDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDesc = (cleanDesc?.isEmpty == true) ? nil : cleanDesc
        let cleanCover = customCoverPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalCover = (cleanCover?.isEmpty == true) ? nil : cleanCover
        _ = try? db.execute("""
            INSERT INTO playlist_meta(playlist_id, description, cover_path, folder_id, pinned, pinned_at)
            VALUES(?1, ?2, ?3, ?4, 0, 0)
            ON CONFLICT(playlist_id) DO UPDATE SET
              description = excluded.description,
              cover_path = excluded.cover_path,
              folder_id = excluded.folder_id
            """, [playlistId, finalDesc, finalCover, folderId])
        changes.publish(.playlistMeta)
    }

    /// Assigns (or clears) a playlist's folder without altering its description, cover, or pin state.
    public func setFolder(playlistId: Int, folderId: Int?) {
        _ = try? db.execute("""
            INSERT INTO playlist_meta(playlist_id, description, cover_path, folder_id, pinned, pinned_at)
            VALUES(?1, NULL, NULL, ?2, 0, 0)
            ON CONFLICT(playlist_id) DO UPDATE SET folder_id = excluded.folder_id
            """, [playlistId, folderId])
        changes.publish(.playlistMeta)
    }

    public func setPlaylistPinned(_ playlistId: Int, pinned: Bool) {
        let pinnedInt = pinned ? 1 : 0
        let pinnedAt = pinned ? clock.unixNow() : 0
        _ = try? db.execute("""
            INSERT INTO playlist_meta(playlist_id, description, cover_path, folder_id, pinned, pinned_at)
            VALUES(?1, NULL, NULL, NULL, ?2, ?3)
            ON CONFLICT(playlist_id) DO UPDATE SET
              pinned = excluded.pinned,
              pinned_at = excluded.pinned_at
            """, [playlistId, pinnedInt, pinnedAt])
        if !pinned {
            _ = try? db.execute("DELETE FROM pinned_items WHERE kind = ?1 AND item_id = ?2",
                                [PinnedItem.Kind.playlist.rawValue, String(playlistId)])
        }
        changes.publish(.playlistMeta)
    }

    private static func metaRow(_ r: SQLRow) -> PlaylistMeta {
        PlaylistMeta(
            playlistId: Int(r[0].int ?? 0),
            description: r[1].text,
            customCoverPath: r[2].text,
            folderId: r[3].int.map { Int($0) },
            pinned: (r[4].int ?? 0) != 0,
            pinnedAt: Int(r[5].int ?? 0)
        )
    }

    // MARK: - Pinned Items

    public func pinnedItems() -> [PinnedItem] {
        let rows = (try? db.query(
            "SELECT kind, item_id, title, subtitle, thumbnail, pinned_at FROM pinned_items ORDER BY pinned_at DESC, rowid DESC"
        )) ?? []
        return rows.compactMap { r in
            guard let rawKind = r[0].text, let kind = PinnedItem.Kind(rawValue: rawKind),
                  let itemId = r[1].text else { return nil }
            return PinnedItem(
                kind: kind,
                itemId: itemId,
                title: r[2].text ?? "",
                subtitle: r[3].text,
                thumbnail: r[4].text,
                pinnedAt: Int(r[5].int ?? 0)
            )
        }
    }

    public func isPinned(kind: PinnedItem.Kind, itemId: String) -> Bool {
        ((try? db.queryOne("SELECT 1 FROM pinned_items WHERE kind = ?1 AND item_id = ?2", [kind.rawValue, itemId])) ?? nil) != nil
    }

    @discardableResult
    public func togglePin(_ item: PinnedItem) -> Bool {
        if isPinned(kind: item.kind, itemId: item.itemId) {
            unpin(kind: item.kind, itemId: item.itemId)
            return false
        }
        let now = item.pinnedAt > 0 ? item.pinnedAt : clock.unixNow()
        _ = try? db.execute("""
            INSERT INTO pinned_items(kind, item_id, title, subtitle, thumbnail, pinned_at)
            VALUES(?1, ?2, ?3, ?4, ?5, ?6)
            ON CONFLICT(kind, item_id) DO UPDATE SET
              title = excluded.title,
              subtitle = excluded.subtitle,
              thumbnail = excluded.thumbnail,
              pinned_at = excluded.pinned_at
            """, [item.kind.rawValue, item.itemId, item.title, item.subtitle, item.thumbnail, now])
        if item.kind == .playlist, let pid = Int(item.itemId) {
            _ = try? db.execute("UPDATE playlist_meta SET pinned = 1, pinned_at = ?1 WHERE playlist_id = ?2", [now, pid])
        }
        changes.publish(.playlistMeta)
        return true
    }

    public func unpin(kind: PinnedItem.Kind, itemId: String) {
        _ = try? db.execute("DELETE FROM pinned_items WHERE kind = ?1 AND item_id = ?2", [kind.rawValue, itemId])
        if kind == .playlist, let pid = Int(itemId) {
            _ = try? db.execute("UPDATE playlist_meta SET pinned = 0, pinned_at = 0 WHERE playlist_id = ?1", [pid])
        }
        changes.publish(.playlistMeta)
    }

    /// Updates cached title/subtitle/thumbnail of a pinned item if it is currently pinned.
    public func refreshPinnedItem(kind: PinnedItem.Kind, itemId: String, title: String, subtitle: String? = nil, thumbnail: String? = nil) {
        _ = try? db.execute("""
            UPDATE pinned_items SET title = ?1, subtitle = COALESCE(?2, subtitle), thumbnail = COALESCE(?3, thumbnail)
            WHERE kind = ?4 AND item_id = ?5
            """, [title, subtitle, thumbnail, kind.rawValue, itemId])
        changes.publish(.playlistMeta)
    }

    // MARK: - Duplicate Detection

    public func duplicateVideoIDs(adding tracks: [Track], to playlist: Playlist) -> Set<String> {
        let existing = Set(playlist.tracks.map(\.videoId))
        return Set(tracks.map(\.videoId)).intersection(existing)
    }

    public func duplicateVideoIDs(adding tracks: [Track], toPlaylistId playlistId: Int) -> Set<String> {
        guard !tracks.isEmpty else { return [] }
        let rows = (try? db.query("SELECT DISTINCT video_id FROM playlist_items WHERE playlist_id = ?1", [playlistId])) ?? []
        let existing = Set(rows.compactMap { $0[0].text })
        return Set(tracks.map(\.videoId)).intersection(existing)
    }

    // MARK: - Track Info & Offline Helpers

    public func trackPlayStats(videoId: String) -> (playCount: Int, lastPlayedAt: Int?) {
        guard let r = try? db.queryOne(
            "SELECT COUNT(*), MAX(played_at) FROM history WHERE video_id = ?1",
            [videoId]
        ) else {
            return (0, nil)
        }
        let count = Int(r[0].int ?? 0)
        let last = r[1].int.map { Int($0) }
        return (count, count > 0 ? last : nil)
    }

    public func isExplicitlyDownloaded(videoId: String) -> Bool {
        ((try? db.queryOne("SELECT 1 FROM pinned_downloads WHERE video_id = ?1", [videoId])) ?? nil) != nil
    }

    public func explicitlyDownloadedVideoIDs() -> Set<String> {
        let rows = (try? db.query("SELECT video_id FROM pinned_downloads")) ?? []
        return Set(rows.compactMap { $0[0].text })
    }

    public func cachedTracks(videoIDs: Set<String>) -> [Track] {
        guard !videoIDs.isEmpty else { return [] }
        let sortedIDs = Array(videoIDs)
        var found: [Track] = []
        // Batch in chunks of 400 to stay well under SQLite variable limits.
        var start = 0
        while start < sortedIDs.count {
            let end = min(start + 400, sortedIDs.count)
            let chunk = Array(sortedIDs[start..<end])
            let placeholders = (1...chunk.count).map { "?\($0)" }.joined(separator: ",")
            let sql = """
                SELECT video_id, title, artist, album, duration, thumbnail
                FROM tracks WHERE video_id IN (\(placeholders))
                ORDER BY updated_at DESC
                """
            if let rows = try? db.query(sql, chunk) {
                found.append(contentsOf: rows.compactMap { TrackRepository.track(from: $0) })
            }
            start = end
        }
        return found
    }

    /// Best known library source match metadata (codec, source label) stored in SQLite for `videoId`.
    public func matchedSourceMeta(videoId: String) -> (source: String, codec: String?)? {
        if let r = try? db.queryOne(
            "SELECT source, codec FROM source_matches WHERE video_id = ?1 AND matched = 1 ORDER BY manual DESC, checked_at DESC LIMIT 1",
            [videoId]
        ), let src = r[0].text {
            let label = src.lowercased() == "plex" ? "Plex" : src.lowercased() == "jellyfin" ? "Jellyfin" : src.capitalized
            return (label, r[1].text)
        }
        if let r = try? db.queryOne(
            "SELECT codec FROM plex_matches WHERE video_id = ?1 AND matched = 1",
            [videoId]
        ) {
            return ("Plex", r[0].text)
        }
        return nil
    }

    // MARK: - Sorting & Grouping Helpers

    public static func sortTracks(_ tracks: [Track], by order: TrackSortOrder, ascending: Bool) -> [Track] {
        switch order {
        case .dateAdded:
            return ascending ? tracks : Array(tracks.reversed())
        case .title:
            return tracks.sorted { a, b in
                let cmp = a.title.localizedCaseInsensitiveCompare(b.title)
                if cmp != .orderedSame { return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                let artistCmp = a.artist.localizedCaseInsensitiveCompare(b.artist)
                if artistCmp != .orderedSame { return ascending ? (artistCmp == .orderedAscending) : (artistCmp == .orderedDescending) }
                return a.videoId < b.videoId
            }
        case .artist:
            return tracks.sorted { a, b in
                let cmp = a.artist.localizedCaseInsensitiveCompare(b.artist)
                if cmp != .orderedSame { return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                let titleCmp = a.title.localizedCaseInsensitiveCompare(b.title)
                if titleCmp != .orderedSame { return ascending ? (titleCmp == .orderedAscending) : (titleCmp == .orderedDescending) }
                return a.videoId < b.videoId
            }
        case .duration:
            return tracks.sorted { a, b in
                switch (a.duration, b.duration) {
                case let (da?, db?) where da != db:
                    return ascending ? (da < db) : (da > db)
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    let titleCmp = a.title.localizedCaseInsensitiveCompare(b.title)
                    if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
                    return a.videoId < b.videoId
                }
            }
        }
    }

    public static func sortLikedEntries(_ entries: [LikedEntry], by order: TrackSortOrder, ascending: Bool) -> [LikedEntry] {
        switch order {
        case .dateAdded:
            return entries.sorted { a, b in
                ascending ? (a.id < b.id) : (a.id > b.id)
            }
        case .title:
            return entries.sorted { a, b in
                let ta = a.track?.title ?? a.title
                let tb = b.track?.title ?? b.title
                let cmp = ta.localizedCaseInsensitiveCompare(tb)
                if cmp != .orderedSame { return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                let aa = a.track?.artist ?? a.artist
                let ab = b.track?.artist ?? b.artist
                let artistCmp = aa.localizedCaseInsensitiveCompare(ab)
                if artistCmp != .orderedSame { return ascending ? (artistCmp == .orderedAscending) : (artistCmp == .orderedDescending) }
                return a.id < b.id
            }
        case .artist:
            return entries.sorted { a, b in
                let aa = a.track?.artist ?? a.artist
                let ab = b.track?.artist ?? b.artist
                let cmp = aa.localizedCaseInsensitiveCompare(ab)
                if cmp != .orderedSame { return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                let ta = a.track?.title ?? a.title
                let tb = b.track?.title ?? b.title
                let titleCmp = ta.localizedCaseInsensitiveCompare(tb)
                if titleCmp != .orderedSame { return ascending ? (titleCmp == .orderedAscending) : (titleCmp == .orderedDescending) }
                return a.id < b.id
            }
        case .duration:
            return entries.sorted { a, b in
                switch (a.track?.duration, b.track?.duration) {
                case let (da?, db?) where da != db:
                    return ascending ? (da < db) : (da > db)
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    let ta = a.track?.title ?? a.title
                    let tb = b.track?.title ?? b.title
                    let cmp = ta.localizedCaseInsensitiveCompare(tb)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return a.id < b.id
                }
            }
        }
    }

    public static func groupByArtist(_ entries: [LikedEntry]) -> [(artist: String, tracks: [Track], thumbnail: String?)] {
        struct Bucket {
            var displayName: String
            var tracks: [Track] = []
            var seenIDs: Set<String> = []
            var thumbnail: String?
        }
        var buckets: [String: Bucket] = [:]
        for e in entries {
            guard e.status != .unmatched, e.status != .error, let track = e.track else { continue }
            let raw = Format.firstArtist(track.artist.isEmpty ? e.artist : track.artist)
            let name = raw.isEmpty ? "Unknown Artist" : raw
            let key = name.lowercased()
            var bucket = buckets[key] ?? Bucket(displayName: name)
            if bucket.seenIDs.insert(track.videoId).inserted {
                bucket.tracks.append(track)
                if bucket.thumbnail == nil, let thumb = track.thumbnail, !thumb.isEmpty {
                    bucket.thumbnail = thumb
                }
            }
            buckets[key] = bucket
        }
        return buckets.values
            .map { (artist: $0.displayName, tracks: $0.tracks, thumbnail: $0.thumbnail) }
            .sorted { $0.artist.localizedCaseInsensitiveCompare($1.artist) == .orderedAscending }
    }

    public static func groupByAlbum(_ entries: [LikedEntry]) -> [(album: String, artist: String, tracks: [Track], thumbnail: String?)] {
        struct Bucket {
            var album: String
            var artist: String
            var tracks: [Track] = []
            var seenIDs: Set<String> = []
            var thumbnail: String?
        }
        var buckets: [String: Bucket] = [:]
        for e in entries {
            guard e.status != .unmatched, e.status != .error, let track = e.track else { continue }
            let rawAlbum = (track.album ?? e.album)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawAlbum.isEmpty else { continue }
            let rawArtist = Format.firstArtist(track.artist.isEmpty ? e.artist : track.artist)
            let artistName = rawArtist.isEmpty ? "Unknown Artist" : rawArtist
            let key = "\(rawAlbum.lowercased())::\(artistName.lowercased())"
            var bucket = buckets[key] ?? Bucket(album: rawAlbum, artist: artistName)
            if bucket.seenIDs.insert(track.videoId).inserted {
                bucket.tracks.append(track)
                if bucket.thumbnail == nil, let thumb = track.thumbnail, !thumb.isEmpty {
                    bucket.thumbnail = thumb
                }
            }
            buckets[key] = bucket
        }
        return buckets.values
            .map { (album: $0.album, artist: $0.artist, tracks: $0.tracks, thumbnail: $0.thumbnail) }
            .sorted { a, b in
                let cmp = a.album.localizedCaseInsensitiveCompare(b.album)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.artist.localizedCaseInsensitiveCompare(b.artist) == .orderedAscending
            }
    }
}
