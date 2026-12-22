import Foundation
import YTPCore

/// `MusicService`: YouTube when on (with track upserts and the offline search fallback), library home/search when
/// off (spec-server 1.1, 6.6, 6.7, 8.5).
public final class MusicCatalog: MusicService, Sendable {
    static let discoverTTL = 3600
    /// Discover isn't recomputed more often than this, whatever was played since.
    static let discoverMinAge = 30 * 60
    /// Shorter queries search only the libraries (a 1-letter YouTube search is a wasted request).
    static let minYouTubeQuery = 2

    let youtube: any YouTubeMusicAPI
    let tracks: any TrackStore
    let settings: any KeyValueStore
    let recommender: Recommender
    let history: HistoryRepository
    let hub: LibraryHub
    let audioCache: any AudioCacheService
    let db: SQLiteDatabase
    let lastfm: LastFmClient
    let scrobble: ScrobbleHub?
    let cache: any ResponseCacheStore
    let clock: any Clock

    init(youtube: any YouTubeMusicAPI, tracks: any TrackStore, settings: any KeyValueStore, recommender: Recommender,
         history: HistoryRepository, hub: LibraryHub, audioCache: any AudioCacheService, db: SQLiteDatabase,
         lastfm: LastFmClient, scrobble: ScrobbleHub? = nil, cache: any ResponseCacheStore, clock: any Clock) {
        self.youtube = youtube; self.tracks = tracks; self.settings = settings; self.recommender = recommender
        self.history = history; self.hub = hub; self.audioCache = audioCache; self.db = db; self.lastfm = lastfm
        self.scrobble = scrobble; self.cache = cache; self.clock = clock
    }

    var youtubeEnabled: Bool { SourceList.youtubeEnabled(settings) }

    private func requireYouTube() throws {
        if !youtubeEnabled { throw YTPError.notConfigured(DeferredResolver.youtubeOffMessage) }
    }

    private static func validBrowseID(_ id: String) throws {
        let ok = !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F
        }
        if !ok { throw YTPError.badRequest("invalid id") }
    }

    // MARK: Home

    public func home(refresh: Bool) async throws -> HomeFeed {
        guard youtubeEnabled else { return HomeFeed(shelves: try await libraryHome(), continuation: nil) }
        var feed = try await youtube.home(refresh: refresh)
        feed.shelves = feed.shelves.nonEmptyShelves
        upsertShelfTracks(feed)
        return feed
    }

    public func homeMore(token: String) async throws -> HomeFeed {
        guard token.contains("|"), token.utf8.count <= 8192 else { throw YTPError.badRequest("invalid token") }
        guard youtubeEnabled else { return HomeFeed() }
        var feed = try await youtube.homeMore(token: token)
        feed.shelves = feed.shelves.nonEmptyShelves
        upsertShelfTracks(feed)
        return feed
    }

    private func upsertShelfTracks(_ feed: HomeFeed) {
        tracks.upsert(feed.shelves.flatMap { $0.items.compactMap(\.track) })
    }

    public func discover() async throws -> [Shelf] { try await buildDiscover() }

    // MARK: Search

    public func searchSongs(_ query: String, limit: Int) async throws -> [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        guard youtubeEnabled, trimmed.count >= Self.minYouTubeQuery else { return await hub.searchLibrary(query, limit: limit) }
        let found = try await youtube.searchSongs(query, limit: limit)
        tracks.upsert(found)
        return found
    }

    public func searchVideos(_ query: String, limit: Int) async throws -> [Track] {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        try requireYouTube()
        let found = try await youtube.searchVideos(query, limit: limit)
        tracks.upsert(found)
        return found
    }

    public func searchAll(_ query: String, filter: SearchFilter?) async throws -> SearchResults {
        try await searchAll(query, filter: filter, allowShortQuery: false)
    }

    public func searchAll(_ query: String, filter: SearchFilter?, allowShortQuery: Bool) async throws -> SearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        let wantsSongs = filter == nil || filter == .songs
        let minLen = allowShortQuery ? 1 : Self.minYouTubeQuery
        guard youtubeEnabled, trimmed.count >= minLen else {
            return SearchResults(songs: wantsSongs ? await hub.searchLibrary(query, limit: 50) : [])
        }
        var folderSongs: [Track] = []
        if wantsSongs, await hub.folder.isReady() { folderSongs = (try? await hub.folder.search(query, limit: 30)) ?? [] }
        let res: SearchResults
        do {
            if filter == .songs {
                res = SearchResults(songs: try await youtube.searchSongs(query, limit: 30))
            } else {
                res = try await youtube.searchAll(query, filter: filter)
            }
        } catch {
            let err = YTPError.wrap(error)
            if case .cancelled = err { throw err }
            Log.warn("youtube search failed, searching the libraries and the audio cache: \(err.message)")
            return await offlineSearch(query, error: err.message, folderSongs: folderSongs)
        }
        var out = res
        tracks.upsert(res.songs + (res.top?.track.map { [$0] } ?? []))
        if !folderSongs.isEmpty {
            var seen = Set(folderSongs.map { Matching.nameKey(artist: $0.artist, title: $0.title) })
            out.songs = folderSongs + res.songs.filter { seen.insert(Matching.nameKey(artist: $0.artist, title: $0.title)).inserted }
        }
        return out
    }

    /// Songs that play without YouTube: library songs and songs with a copy in the audio cache.
    private func offlineSearch(_ query: String, error: String, folderSongs: [Track]) async -> SearchResults {
        let words = Matching.normalize(query).split(separator: " ").map(String.init)
        var songs = await hub.searchLibrary(query, limit: 50)
        var seen = Set(songs.map { Matching.nameKey(artist: $0.artist, title: $0.title) })
        for t in folderSongs where seen.insert(Matching.nameKey(artist: t.artist, title: t.title)).inserted { songs.append(t) }
        for vid in await audioCache.freshVideoIDs().sorted() {
            guard let t = tracks.track(vid) else { continue }
            let hay = Matching.normalize("\(t.artist) \(t.title) \(t.album ?? "")")
            if words.allSatisfy({ hay.contains($0) }) && seen.insert(Matching.nameKey(artist: t.artist, title: t.title)).inserted { songs.append(t) }
        }
        let brief = String((error.split(separator: "\n").first.map(String.init) ?? error).prefix(160))
        return SearchResults(songs: songs, fallback: brief)
    }

    // MARK: Browse (YouTube only)

    public func artist(id: String) async throws -> ArtistPage {
        try Self.validBrowseID(id)
        try requireYouTube()
        let page = try await youtube.artist(id: id)
        tracks.upsert(page.topSongs)
        return page
    }

    public func artistLookup(name: String) async throws -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { throw YTPError.badRequest("name required") }
        try requireYouTube()
        return try await youtube.artistID(forName: n)
    }

    public func browseGrid(id: String, params: String?) async throws -> GridPage {
        try Self.validBrowseID(id)
        try requireYouTube()
        return try await youtube.browseGrid(id: id, params: params)
    }

    public func radio(videoId: String) async throws -> [Track] {
        guard youtubeEnabled else {
            let seed = try await trackOrFetch(videoId)
            let recs = try await recommender.libraryForTrack(seed, limit: 50, exclude: [])
            return [seed] + recs
        }
        if !MediaID.isLibraryOnlyId(videoId) && !MediaID.isDeferredId(videoId) {
            let found = try await youtube.watchPlaylist(videoId: videoId, playlistId: nil, limit: 50)
            tracks.upsert(found)
            return found
        }
        let seed = try await trackOrFetch(videoId)
        guard let id = await recommender.youtubeSeed(seed) else { return [seed] }
        var found = try await youtube.watchPlaylist(videoId: id, playlistId: nil, limit: 50)
        tracks.upsert(found)
        found.removeAll { $0.videoId == id }
        return [seed] + found
    }

    public func playlist(id: String) async throws -> [Track] {
        try requireYouTube()
        let found: [Track]
        if id.hasPrefix("MPSP") { found = try await youtube.podcast(id: id).tracks } else { found = try await youtube.playlistTracks(id: id, limit: 500) }
        tracks.upsert(found)
        return found
    }

    public func playlistInfo(id: String) async throws -> HeaderInfo {
        try requireYouTube()
        return try await youtube.playlistInfo(id: id)
    }

    public func podcast(id: String) async throws -> TrackPage {
        try requireYouTube()
        let page = try await youtube.podcast(id: id)
        tracks.upsert(page.tracks)
        return page
    }

    public func podcastMore(id: String, token: String) async throws -> TrackPage {
        try requireYouTube()
        let page = try await youtube.podcastMore(token: token)
        tracks.upsert(page.tracks)
        return page
    }

    // MARK: Tracks

    public func track(videoId: String) async throws -> Track { try await trackOrFetch(videoId) }

    /// DB first, then Plex/Jellyfin/YouTube metadata (`track_or_fetch`).
    func trackOrFetch(_ videoId: String) async throws -> Track {
        if let t = tracks.track(videoId) { return t }
        if MediaID.isDeferredId(videoId) { throw YTPError.notFound("not found") }
        func unreachable(_ e: Error) -> YTPError { .notConfigured(YTPError.wrap(e).message) }
        let found: Track
        if let own = MediaID.libraryItem(videoId), own.source == .plex {
            do { guard let item = try await hub.plex.itemByID(own.itemId) else { throw YTPError.notFound("not found") }; found = item.track }
            catch let e as YTPError { if case .notFound = e { throw e }; throw unreachable(e) } catch { throw unreachable(error) }
        } else if let own = MediaID.libraryItem(videoId), own.source == .jellyfin {
            do { guard let item = try await hub.jellyfin.itemByID(own.itemId) else { throw YTPError.notFound("not found") }; found = item.track }
            catch let e as YTPError { if case .notFound = e { throw e }; throw unreachable(e) } catch { throw unreachable(error) }
        } else if youtubeEnabled {
            found = try await youtube.songInfo(videoId: videoId)
        } else {
            throw YTPError.notFound("not found")
        }
        tracks.upsert([found])
        return found
    }

    public func recommendations(for track: Track, limit: Int, exclude: Set<String>) async throws -> [Track] {
        try await recommender.forTrack(track, limit: limit, exclude: exclude)
    }
}
