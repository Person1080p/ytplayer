import Foundation
import YTPCore

/// Runs `transform` over `items` with at most `width` in flight, results in input order (`stream::buffered`).
func bufferedMap<T: Sendable, R: Sendable>(_ items: [T], width: Int, _ transform: @escaping @Sendable (T) async -> R?) async -> [R] {
    var results = [R?](repeating: nil, count: items.count)
    await withTaskGroup(of: (Int, R?).self) { group in
        var next = 0
        func launch() {
            guard next < items.count else { return }
            let i = next, item = items[i]
            next += 1
            group.addTask { (i, await transform(item)) }
        }
        for _ in 0..<min(width, items.count) { launch() }
        while let (i, r) = await group.next() {
            results[i] = r
            launch()
        }
    }
    return results.compactMap { $0 }
}

/// `recommend::for_track` / `library_for_track` (spec-server 6.5): YouTube radio blended 2:1 with similar tracks
/// from enabled scrobbling services (Last.fm, ListenBrainz, Libre.fm); with YouTube off the same from library sources.
public final class Recommender: Sendable {
    let youtube: any YouTubeMusicAPI
    let lastfm: LastFmClient
    let scrobble: ScrobbleHub?
    let deferred: DeferredResolver
    let tracks: any TrackStore
    let settings: any KeyValueStore
    let random: any RandomSource
    let libraries: LibraryHub
    public let contentFilters: ContentFilterStore?

    init(youtube: any YouTubeMusicAPI, lastfm: LastFmClient, scrobble: ScrobbleHub? = nil, deferred: DeferredResolver,
         tracks: any TrackStore, settings: any KeyValueStore, random: any RandomSource, libraries: LibraryHub,
         contentFilters: ContentFilterStore? = nil) {
        self.youtube = youtube; self.lastfm = lastfm; self.scrobble = scrobble; self.deferred = deferred
        self.tracks = tracks; self.settings = settings; self.random = random; self.libraries = libraries
        self.contentFilters = contentFilters
    }

    func isExcluded(_ track: Track) -> Bool {
        contentFilters?.shouldExclude(track) ?? false
    }

    var youtubeEnabled: Bool { SourceList.youtubeEnabled(settings) }

    /// The YouTube video to seed radio with (nil with YouTube off or when nothing convincing exists).
    public func youtubeSeed(_ seed: Track) async -> String? {
        guard youtubeEnabled else { return nil }
        if MediaID.isDeferredId(seed.videoId) { return (try? await deferred.deferredYouTubeID(seed.videoId)) ?? nil }
        if !MediaID.isLibraryOnlyId(seed.videoId) { return seed.videoId }
        let query = "\(Matching.primaryArtist(seed.artist)) \(seed.title)"
        guard let results = try? await youtube.searchSongs(query, limit: 5) else { return nil }
        var best: (Double, Track)?
        for t in results {
            let s = Matching.score(wantTitle: seed.title, wantArtist: seed.artist, wantDuration: seed.duration,
                                   candTitle: t.title, candArtist: t.artist, candDuration: t.duration)
            if s >= 0.6, best == nil || s >= best!.0 { best = (s, t) }
        }
        return best?.1.videoId
    }

    /// YouTube searches one recommendation pass may spend on songs never looked up before (each is 1-3 searches):
    /// a screen waits for these, background top-ups can afford a few more (docs/YOUTUBE-BUDGET.md).
    static var newLookupBudget: Int { RequestContext.priority == .background ? 3 : 2 }

    /// Artist/title pairs to YouTube tracks. Remembered matches are free; at most `newLookups` unknown songs are
    /// searched (one at a time: the governor spaces them anyway), the rest are skipped this time.
    func resolveMany(_ pairs: [(artist: String, title: String)], newLookups: Int = Recommender.newLookupBudget) async -> [Track] {
        var out: [Track] = []
        var budget = newLookups
        for p in pairs {
            if let cf = contentFilters, cf.isArtistBlocked(p.artist) { continue }
            switch deferred.remembered(artist: p.artist, title: p.title) {
            case .some(.some):
                if let t = try? await deferred.resolve(artist: p.artist, title: p.title, duration: nil, force: false), !isExcluded(t) { out.append(t) }
            case .some(.none):
                continue
            case .none:
                guard budget > 0, youtubeEnabled else { continue }
                budget -= 1
                if let t = (try? await deferred.resolve(artist: p.artist, title: p.title, duration: nil, force: false)) ?? nil, !isExcluded(t) { out.append(t) }
            }
        }
        return out
    }

    func scrobbleSimilarRefs(_ seed: Track, limit: Int) async -> [LastFmTrackRef] {
        guard !seed.artist.isEmpty else { return [] }
        var sources: [any ScrobbleTarget] = []
        if let scrobble {
            sources = scrobble.recommendationTargets
            // Preserve Last.fm API-key-only similar tracks when keys exist and recommendations toggle isn't explicitly off.
            if !sources.contains(where: { $0.id == ScrobbleTargetID.lastfm }), lastfm.hasKeys,
               (settings.bool(SettingsKey.scrobbleRecommendationsEnabled(ScrobbleTargetID.lastfm)) ?? true) {
                sources.insert(scrobble.lastfm, at: 0)
            }
        } else if lastfm.hasKeys {
            sources = [LastFmTarget(client: lastfm)]
        }
        guard !sources.isEmpty else { return [] }
        var seen = Set<String>()
        var out: [LastFmTrackRef] = []
        for t in sources {
            guard let sim = try? await t.similarTracks(artist: seed.artist, title: seed.title, limit: limit) else { continue }
            for ref in sim where seen.insert(Matching.nameKey(artist: ref.artist, title: ref.title)).inserted {
                out.append(ref)
            }
        }
        return out
    }

    func lastfmSimilar(_ seed: Track, n: Int) async -> [Track] {
        let sim = await scrobbleSimilarRefs(seed, limit: n * 2)
        guard !sim.isEmpty else { return [] }
        return await resolveMany(sim.prefix(n).map { ($0.artist, $0.title) })
    }

    /// Up to `limit` tracks to follow `seed`, excluding `exclude` video ids.
    public func forTrack(_ seed: Track, limit: Int, exclude: Set<String>) async throws -> [Track] {
        guard youtubeEnabled else { return try await libraryForTrack(seed, limit: limit, exclude: exclude) }
        async let radio: [Track] = {
            guard let id = await self.youtubeSeed(seed) else { return [] }
            // One `next` page (~25 songs) is plenty: the queue tops itself up when it runs low.
            do { return try await self.youtube.watchPlaylist(videoId: id, playlistId: nil, limit: min(limit + 10, 25)) } catch {
                Log.warn("youtube radio failed: \(error)")
                return []
            }
        }()
        async let similar = lastfmSimilar(seed, n: limit / 3 + 2)
        let yt = await radio, lf = await similar

        var seenIds = exclude
        seenIds.insert(seed.videoId)
        var seenNames: Set<String> = [Matching.nameKey(artist: seed.artist, title: seed.title)]
        var out: [Track] = []
        var yi = yt.makeIterator(), li = lf.makeIterator()
        var turn = 0
        while out.count < limit {
            let next: Track?
            if turn % 3 == 2 { next = li.next() ?? yi.next() } else { next = yi.next() ?? li.next() }
            guard let t = next else { break }
            if isExcluded(t) { continue }
            turn += 1
            if seenIds.insert(t.videoId).inserted && seenNames.insert(Matching.nameKey(artist: t.artist, title: t.title)).inserted {
                out.append(t)
            }
        }
        tracks.upsert(out)
        return out
    }

    // MARK: Library (YouTube off)

    public func libraryForTrack(_ seed: Track, limit: Int, exclude: Set<String>) async throws -> [Track] {
        async let sim = libraryAndSimilar(seed, limit)
        async let art = libraryByArtist(seed)
        let similar = await sim
        let byArtist = random.shuffled(await art)

        var seenIds = exclude
        seenIds.insert(seed.videoId)
        var seenNames: Set<String> = [Matching.nameKey(artist: seed.artist, title: seed.title)]
        var out: [Track] = []
        func add(_ t: Track) {
            if out.count < limit && !isExcluded(t) && seenIds.insert(t.videoId).inserted && seenNames.insert(Matching.nameKey(artist: t.artist, title: t.title)).inserted {
                out.append(t)
            }
        }
        similar.forEach(add)
        let artistCap = out.count + (limit + 1) / 2
        for t in byArtist {
            if out.count >= artistCap { break }
            add(t)
        }
        if out.count < limit {
            for t in await randomLibrary((limit - out.count) * 2) { add(t) }
        }
        tracks.upsert(out)
        return out
    }

    func libraryAndSimilar(_ seed: Track, _ n: Int) async -> [Track] {
        let sim = await scrobbleSimilarRefs(seed, limit: n * 2)
        guard !sim.isEmpty else { return [] }
        let hub = libraries
        return await bufferedMap(Array(sim.prefix(n)), width: 4) { s in
            await hub.bestMatch(Track(videoId: "", title: s.title, artist: s.artist))
        }
    }

    func libraryByArtist(_ seed: Track) async -> [Track] {
        let artist = Matching.primaryArtist(seed.artist)
        guard !artist.isEmpty else { return [] }
        return await libraries.searchLibrary(artist, limit: 100).filter { Matching.primaryArtist($0.artist) == artist && !isExcluded($0) }
    }

    func randomLibrary(_ n: Int) async -> [Track] {
        var out: [Track] = []
        for s in await libraries.planner.libraries() { out += libraries.randomTracks(s, n) }
        let filtered = contentFilters?.filter(out) ?? out
        return random.shuffled(filtered)
    }
}
