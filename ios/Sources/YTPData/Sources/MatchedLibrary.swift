import Foundation
import YTPCore

/// A cached match of a song (`plex_matches` / `source_matches`).
struct StoredMatch: Sendable {
    var item: LibraryItem?
    var checkedAt: Int
    var manual: Bool
    var version: Int
}

/// Persistence of automatic and manual matches for Plex (`plex_matches`) and Jellyfin (`source_matches`).
struct LibraryMatchStore: Sendable {
    let db: SQLiteDatabase
    let source: LibrarySourceId
    let clock: any Clock
    let version: Int

    func cached(_ videoId: String) -> StoredMatch? {
        let row: SQLRow?
        switch source {
        case .plex:
            row = try? db.queryOne("""
                SELECT matched, rating_key, part_key, codec, title, artist, checked_at, manual, version
                FROM plex_matches WHERE video_id=?1
                """, [videoId])
        default:
            row = try? db.queryOne("""
                SELECT matched, item_id, NULL, codec, title, artist, checked_at, manual, version
                FROM source_matches WHERE source=?1 AND video_id=?2
                """, [source.rawValue, videoId])
        }
        guard let r = row else { return nil }
        var item: LibraryItem?
        if r[0].int == 1, let id = r[1].text, !id.isEmpty {
            item = LibraryItem(source: source, itemId: id, title: r[4].text ?? "", artist: r[5].text ?? "",
                               codec: r[3].text, partKey: r[2].text)
        }
        return StoredMatch(item: item, checkedAt: Int(r[6].int ?? 0), manual: r[7].int == 1, version: Int(r[8].int ?? 0))
    }

    func store(_ videoId: String, _ item: LibraryItem?, manual: Bool) {
        let now = clock.unixNow()
        switch source {
        case .plex:
            _ = try? db.execute("""
                INSERT OR REPLACE INTO plex_matches(video_id,matched,rating_key,part_key,codec,title,artist,checked_at,manual,version)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                """, [videoId, item != nil, item?.itemId, item?.partKey, item?.codec, item?.title, item?.artist, now, manual, version])
        default:
            _ = try? db.execute("""
                INSERT OR REPLACE INTO source_matches(source,video_id,matched,item_id,codec,title,artist,checked_at,manual,version)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                """, [source.rawValue, videoId, item != nil, item?.itemId, item?.codec, item?.title, item?.artist, now, manual, version])
        }
    }

    func forget(_ videoId: String) {
        switch source {
        case .plex: _ = try? db.execute("DELETE FROM plex_matches WHERE video_id=?1", [videoId])
        default: _ = try? db.execute("DELETE FROM source_matches WHERE source=?1 AND video_id=?2", [source.rawValue, videoId])
        }
    }

    func clear() {
        switch source {
        case .plex: _ = try? db.execute("DELETE FROM plex_matches")
        default: _ = try? db.execute("DELETE FROM source_matches WHERE source=?1", [source.rawValue])
        }
    }
}

/// Plex and Jellyfin share one matching algorithm (spec-server 8.2, 8.6); this protocol supplies the library-specific
/// calls and the extension implements `LibrarySource` on top.
protocol MatchedLibrary: LibrarySource {
    var matchStore: LibraryMatchStore { get }
    var matchThreshold: Double { get }
    var negativeTTL: Int { get }
    var searchLimitForMatching: Int { get }
    var clockRef: any Clock { get }
    /// Whether a server is configured.
    func isConfigured() -> Bool
    func rawSearch(_ query: String, limit: Int) async throws -> [LibraryItem]
    func itemByID(_ itemId: String) async throws -> LibraryItem?
    /// Extra title fallback search (Jellyfin: the raw title when it differs from the normalized one).
    var searchesRawTitle: Bool { get }
    func normalizeItemId(_ raw: String) -> String?
    var noLongerThereMessage: String { get }
}

extension MatchedLibrary {
    var matchThreshold: Double { Matching.matchThreshold }
    var negativeTTL: Int { 3 * 86400 }
    var searchLimitForMatching: Int { 50 }
    var searchesRawTitle: Bool { false }
    func normalizeItemId(_ raw: String) -> String? { raw }

    public func isReady() async -> Bool { isConfigured() }

    public func search(_ query: String, limit: Int) async throws -> [Track] {
        guard isConfigured() else { return [] }
        return try await rawSearch(query, limit: limit).map(\.track)
    }

    /// Library items that could be `track`, best first, with their match score.
    func candidates(_ track: Track) async throws -> [(item: LibraryItem, score: Double)] {
        let titleQ = Matching.normalize(track.title)
        var hits = try await rawSearch(titleQ, limit: searchLimitForMatching)
        if hits.isEmpty && searchesRawTitle && track.title.trimmingCharacters(in: .whitespaces).lowercased() != titleQ {
            hits = try await rawSearch(track.title, limit: searchLimitForMatching)
        }
        if hits.isEmpty {
            hits = try await rawSearch("\(Matching.primaryArtist(track.artist)) \(titleQ)", limit: searchLimitForMatching)
        }
        return Matching.rankHits(hits, want: Matching.Want(track)) {
            Matching.Candidate(title: $0.title, artist: $0.artist, albumArtist: $0.albumArtist, album: $0.album, duration: $0.duration)
        }.map { ($0.hit, $0.score) }
    }

    /// The item a library-only id points at (cached; fetched and stored as manual otherwise).
    func itemForOwnID(_ videoId: String) async throws -> LibraryItem? {
        guard let own = MediaID.libraryItem(videoId), own.source == id else { return nil }
        if let m = matchStore.cached(videoId), let item = m.item { return item }
        guard let found = try await itemByID(own.itemId) else { return nil }
        matchStore.store(videoId, found, manual: true)
        return found
    }

    public func findItem(for track: Track) async throws -> LibraryItem? {
        if MediaID.ownLibrary(track.videoId) == id { return try await itemForOwnID(track.videoId) }
        guard isConfigured() else { return nil }
        let version = matchStore.version
        if let m = matchStore.cached(track.videoId) {
            if m.manual || (m.item != nil && m.version >= version) { return m.item }
            if m.item == nil && m.version >= 1 && clockRef.unixNow() - m.checkedAt < negativeTTL { return nil }
        }
        let found = try await candidates(track).first { $0.score >= matchThreshold }?.item
        matchStore.store(track.videoId, found, manual: false)
        return found
    }

    public func choice(for track: Track) async throws -> LibraryChoice {
        let mode: LibraryChoice.Mode
        var stored: LibraryItem?
        if let m = matchStore.cached(track.videoId) {
            if m.manual {
                mode = m.item != nil ? .picked : .off
                stored = m.item
            } else {
                mode = .auto
                stored = m.version >= matchStore.version ? m.item : nil
            }
        } else {
            mode = .auto
        }
        let cands = try await candidates(track)
        var current: String?
        if mode != .off {
            current = stored?.itemId ?? (mode == .auto ? cands.first { $0.score >= matchThreshold }?.item.itemId : nil)
        }
        let list = cands.filter { $0.score >= 0.5 }.prefix(30).map {
            LibraryChoice.Candidate(track: $0.item.track, score: $0.score,
                                    live: Matching.looksLive(title: $0.item.title, album: $0.item.album))
        }
        return LibraryChoice(mode: mode, current: current, candidates: Array(list))
    }

    public func setMatch(videoId: String, itemId: String) async throws -> Track {
        var raw = itemId
        if raw.hasPrefix(MediaID.jellyfinPrefix) { raw = String(raw.dropFirst(MediaID.jellyfinPrefix.count)) }
        if raw.hasPrefix(MediaID.plexPrefix) { raw = String(raw.dropFirst(MediaID.plexPrefix.count)) }
        guard let normalized = normalizeItemId(raw) else { throw YTPError.badRequest("not a Jellyfin item id") }
        guard let item = try await itemByID(normalized) else { throw YTPError.badRequest(noLongerThereMessage) }
        matchStore.store(videoId, item, manual: true)
        return item.track
    }

    public func clearMatch(videoId: String, mode: LibraryChoice.Mode) async throws {
        switch mode {
        case .off: matchStore.store(videoId, nil, manual: true)
        case .auto, .picked: matchStore.forget(videoId)
        }
    }
}

// MARK: - Shared helpers

enum StreamMath {
    /// MP3 bitrate for a transcode within `budget` (320 when unlimited, never below 64).
    static func plexBitrate(_ budget: Int?) -> Int {
        let b = budget ?? 320
        return [320, 256, 192, 128, 96, 64].first { $0 <= b } ?? 64
    }
}

/// `urlencoding::encode` equivalent (everything but unreserved).
func percentEncode(_ s: String) -> String { URLEncoding.formComponent(s) }
